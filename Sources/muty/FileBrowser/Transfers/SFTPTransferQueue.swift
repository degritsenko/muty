import Observation
import Foundation

struct SFTPProgress {
  let name: String
  let bytes: UInt64
  let total: UInt64?
  var filesCopied: Int? = nil
}

struct SFTPTransfer: Codable, Identifiable {
  enum Privilege: String, Codable { case user, root }
  enum Kind: String, Codable { case upload, download, uploadDirectory, downloadDirectory }
  enum State: String, Codable {
    case waiting = "Waiting"
    case copying = "Copying"
    case interrupted = "Interrupted"
    case done = "Done"
    case failed = "Failed"
    case cancelled = "Cancelled"
    case skipped = "Skipped"
  }
  var id = UUID()
  let kind: Kind
  let source: String
  var destination: String
  var state: State = .waiting
  var error: String?
  var privilege: Privilege?
  var size: UInt64? = nil
  var replacementAllowed: Bool? = nil
  var atomicDirectory: Bool? = nil
  var symbolicLink: Bool? = nil
  var countsProgress: Bool { !isDirectory || atomicDirectory == true }
  var isUpload: Bool { kind == .upload || kind == .uploadDirectory }
  var isDirectory: Bool { kind == .uploadDirectory || kind == .downloadDirectory }
  var canRetry: Bool { state == .failed || state == .cancelled || state == .interrupted }
  var isFinished: Bool { state != .waiting && state != .copying && state != .interrupted }
  var needsRecovery: Bool { !isFinished || state == .failed }

  // Paths on the server may differ only in Unicode normalization.
  struct Route: Hashable {
    let source, destination: Data
    let kind: Kind
    let privilege: Privilege
    let link: Bool
  }
  var route: Route? {
    guard let privilege, countsProgress else { return nil }
    return Route(source: Data(source.utf8), destination: Data(destination.utf8),
                 kind: kind, privilege: privilege, link: symbolicLink == true)
  }
}

enum SFTPTransferRequest {
  case upload([URL], to: String)
  case download([BrowserFile], to: String)
}

struct SFTPConflictResolution {
  enum Choice { case replace, skip, keepBoth, cancel }
  let choice: Choice
  var applyToAll = false
}

@MainActor
protocol SFTPTransferExecuting: AnyObject {
  var omittedMetadata: Bool { get }
  var mergesDirectories: Bool { get }
  func plan(_ request: SFTPTransferRequest) async throws -> [SFTPTransfer]
  func destinationExists(for transfer: SFTPTransfer) async throws -> Bool
  func canReplace(_ transfer: SFTPTransfer) async throws -> Bool
  func availableDestination(for transfer: SFTPTransfer) async throws -> String
  func copy(
    _ transfer: SFTPTransfer, to destination: String, replace: Bool,
    progress: @escaping @MainActor (SFTPProgress) -> Void) async throws
  func setPaused(_ paused: Bool)
  func cancel()
}

extension SFTPTransferExecuting {
  var omittedMetadata: Bool { false }
  var mergesDirectories: Bool { true }
  func canReplace(_ transfer: SFTPTransfer) async throws -> Bool { true }
}

@MainActor
@Observable
final class SFTPTransferQueue {
  private(set) var items: [SFTPTransfer] = []
  private(set) var awaitingStart = false
  private(set) var persistenceError: String?
  private(set) var completionNotice: OperationNotice?
  @ObservationIgnored private var completionDismissal: Task<Void, Never>?
  let recoveryStore: SFTPTransferQueueStore?
  private let save: (([SFTPTransfer], [UUID]) throws -> Void)?
  @ObservationIgnored private var pendingRemovals = Set<UUID>()

  init(recoveryStore: SFTPTransferQueueStore? = nil, loadError: Error? = nil,
       save: (([SFTPTransfer], [UUID]) throws -> Void)? = nil) {
    self.recoveryStore = recoveryStore
    self.save = save
    persistenceError = loadError.map { "Could not restore the transfer queue: " + $0.localizedDescription }
  }

  func restore(owner: UUID) {
    guard self.owner == owner, operation == nil, let recoveryStore else { return }
    let restored = recoveryStore.takeRecovered().map { item in
      var item = item
      if item.state == .copying || (item.state == .waiting && item.privilege != privilege) {
        item.state = .interrupted
      }
      return item
    }
    guard !restored.isEmpty else { return }
    items.append(contentsOf: restored)
    if restored.contains(where: { $0.state == .waiting || $0.state == .interrupted }) {
      awaitingStart = true
    }
  }

  private func saveItems(_ updated: [SFTPTransfer] = [], removing removed: [UUID] = []) {
    for id in removed { transferredBytes.removeValue(forKey: id) }
    guard let save, !updated.isEmpty || !removed.isEmpty else { return }
    pendingRemovals.formUnion(removed)
    do {
      // Reconcile the current queue if a previous write failed.
      try save(persistenceError == nil ? updated : items, Array(pendingRemovals))
      pendingRemovals.removeAll()
      persistenceError = nil
    } catch {
      persistenceError = "Could not save the transfer queue: " + error.localizedDescription
    }
  }

  func start(owner: UUID) {
    guard self.owner == owner, operation == nil else { return }
    awaitingStart = false
  }
  private(set) var paused = false
  private(set) var running = false
  private(set) var transferredBytes: [UUID: UInt64] = [:]
  private(set) var bytesPerSecond: Double?
  private var metadataWarning = false
  private var speedSamples: [(time: TimeInterval, bytes: UInt64)] = []

  var fileCount: Int { items.filter { $0.countsProgress }.count }
  var completedFileCount: Int { items.filter { $0.countsProgress && $0.state == .done }.count }
  var totalFileBytes: Double? {
    let files = items.filter { $0.countsProgress && $0.state != .skipped }
    guard !files.isEmpty, files.allSatisfy({ $0.size != nil }) else { return nil }
    return files.reduce(0) { $0 + Double($1.size ?? 0) }
  }
  var copiedFileBytes: Double {
    items.filter { $0.countsProgress && $0.state != .skipped }.reduce(0) { total, item in
      total + Double(item.state == .done ? (item.size ?? transferredBytes[item.id] ?? 0) : (transferredBytes[item.id] ?? 0))
    }
  }
  var remainingSeconds: Double? {
    guard running, !paused, let rate = bytesPerSecond, rate > 0,
          let total = totalFileBytes, total > copiedFileBytes,
          !items.contains(where: { $0.state == .failed || $0.state == .cancelled || $0.state == .interrupted }) else { return nil }
    return (total - copiedFileBytes) / rate
  }

  private func recordProgress(_ value: SFTPProgress, id: UUID) {
    transferredBytes[id] = value.bytes
    if let index = items.firstIndex(where: { $0.id == id }), let total = value.total {
      items[index].size = max(total, value.bytes)
    }
    let now = ProcessInfo.processInfo.systemUptime
    speedSamples.append((now, value.bytes))
    speedSamples.removeAll { now - $0.time > 5 }
    guard !paused, let first = speedSamples.first, now - first.time >= 2,
          value.bytes >= first.bytes else { bytesPerSecond = nil; return }
    bytesPerSecond = Double(value.bytes - first.bytes) / (now - first.time)
  }

  var localPath: String?
  var remotePath: String?
  @ObservationIgnored private var owner: UUID?
  @ObservationIgnored private var privilege: SFTPTransfer.Privilege?
  @ObservationIgnored private var executor: (any SFTPTransferExecuting)?
  @ObservationIgnored private var operation: UUID?
  @ObservationIgnored private var isolatedTransfer: UUID?
  private(set) var cancelled = false

  var hasPending: Bool { items.contains { $0.state == .waiting } }

  func attach(owner: UUID, executor: any SFTPTransferExecuting, privilege: SFTPTransfer.Privilege? = nil) {
    if let previous = self.owner {
      if previous != owner || operation != nil { detach(owner: previous, discardCancelled: false) }
      else { self.executor?.cancel() }
    }
    self.owner = owner
    self.executor = executor
    self.privilege = privilege
  }

  func detach(owner: UUID, discardCancelled: Bool = true) {
    guard self.owner == owner else { return }
    executor?.cancel()
    operation = nil
    isolatedTransfer = nil
    running = false
    if save != nil && (hasPending || items.contains(where: { $0.state == .copying })) {
      awaitingStart = true
      paused = false
    }
    let copying = items.indices.filter { items[$0].state == .copying }
    for index in copying { items[index].state = save == nil || cancelled ? .cancelled : .interrupted }
    saveItems(copying.map { items[$0] })
    self.owner = nil
    executor = nil
    privilege = nil
    if discardCancelled && items.contains(where: { $0.state == .cancelled }) {
      let discarded = items.filter { $0.state == .cancelled }.map(\.id)
      items.removeAll { $0.state == .cancelled }
      saveItems(removing: discarded)
      if !items.contains(where: \.needsRecovery) { clearFinished() }
    }
    if let recoveryStore, persistenceError == nil, items.contains(where: \.needsRecovery) {
      recoveryStore.returnForRecovery(items)
      items.removeAll()
      transferredBytes.removeAll()
      awaitingStart = false
      paused = false
    }
  }

  func pause(owner: UUID) {
    guard self.owner == owner, running else { return }
    paused = true
    speedSamples = []
    bytesPerSecond = nil
    executor?.setPaused(true)
  }

  func resume(owner: UUID) {
    guard self.owner == owner else { return }
    paused = false
    speedSamples = []
    bytesPerSecond = nil
    executor?.setPaused(false)
  }

  func cancel(owner: UUID) {
    guard self.owner == owner, operation != nil else { return }
    cancelled = true
    paused = false
    if running && isolatedTransfer == nil {
      let waiting = items.indices.filter { items[$0].state == .waiting }
      for index in waiting { items[index].state = .cancelled }
      saveItems(waiting.map { items[$0] })
    }
    executor?.cancel()
  }

  func retries(id: UUID?) -> [SFTPTransfer] {
    items.filter { $0.canRetry && ($0.id == id || (id == nil && $0.state != .interrupted)) }
  }

  func retry(owner: UUID, id: UUID? = nil, approved: Set<UUID> = []) {
    guard self.owner == owner, operation == nil else { return }
    let retrying = items.indices.filter { index in
      let item = items[index]
      return item.canRetry && (item.id == id || (id == nil && item.state != .interrupted)) &&
        (item.privilege == privilege || approved.contains(item.id))
    }
    for index in retrying {
      transferredBytes.removeValue(forKey: items[index].id)
      items[index].state = .waiting
      items[index].error = nil
      items[index].privilege = privilege
    }
    saveItems(retrying.map { items[$0] })
    resume(owner: owner)
  }

  var canClear: Bool {
    operation == nil && items.contains { $0.isFinished || $0.state == .interrupted }
  }

  func clearFinished(includingInterrupted: Bool = false) {
    guard operation == nil else { return }
    let finished = Set(items.filter { $0.isFinished || (includingInterrupted && $0.state == .interrupted) }.map(\.id))
    items.removeAll { finished.contains($0.id) }
    saveItems(removing: Array(finished))
  }

  @discardableResult
  func clearSuccessful() -> Int? {
    guard operation == nil, !items.isEmpty,
          items.allSatisfy({ $0.state == .done || $0.state == .skipped }) else { return nil }
    let skipped = items.filter { $0.state == .skipped }.count
    clearFinished()
    return skipped
  }

  func showCompletion(owner: UUID, skipped: Int, cleanupSucceeded: Bool) {
    guard self.owner == owner, operation == nil else { return }
    let result = skipped == 0 ? "Completed" : "Completed with skipped items (\(skipped) skipped)"
    var message = cleanupSucceeded ? result : result + " · Cleanup incomplete"
    if metadataWarning { message += " · Some optional SMB metadata was not preserved" }
    showCompletion(owner: owner, message: message, kind: cleanupSucceeded && skipped == 0 && !metadataWarning ? .success : .warning)
  }

  func showCompletion(owner: UUID, message: String, kind: OperationNotice.Kind) {
    guard self.owner == owner, operation == nil else { return }
    completionDismissal?.cancel()
    completionNotice = OperationNotice(message: message, kind: kind)
    completionDismissal = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(4)) }
      catch { return }
      guard !Task.isCancelled else { return }
      self?.completionNotice = nil
      self?.completionDismissal = nil
    }
  }

  // A run retains its adapter, but only its current owner may publish results.
  // Reconnect can replace the owner while an old asynchronous call is returning.
  func run(
    owner: UUID, request: SFTPTransferRequest? = nil, only transferID: UUID? = nil,
    resolveConflict: (SFTPTransfer) -> SFTPConflictResolution,
    progress: @escaping @MainActor (SFTPProgress) -> Void = { _ in },
    status: (String) -> Void = { _ in }
  ) async throws {
    guard self.owner == owner, operation == nil, let executor else { return }
    completionDismissal?.cancel()
    completionDismissal = nil
    if completionNotice != nil { completionNotice = nil }
    let token = UUID()
    operation = token
    isolatedTransfer = transferID
    // Reconcile only failures that predate this run, never pending work or Keep Both copies.
    let oldFailures = Set((items + (recoveryStore?.recovered ?? [])).filter { $0.state == .failed }.map(\.id))
    var completed = Set<SFTPTransfer.Route>()
    cancelled = false
    defer {
      if operation == token {
        if !completed.isEmpty {
          let obsolete: (SFTPTransfer) -> Bool = { item in
            oldFailures.contains(item.id) && item.state == .failed && item.route.map(completed.contains) == true
          }
          var removed = items.filter(obsolete).map(\.id)
          items.removeAll(where: obsolete)
          removed += recoveryStore?.discardFailures(matching: obsolete) ?? []
          saveItems(removing: removed)
        }
        operation = nil
        isolatedTransfer = nil
        running = false
        if awaitingStart && !items.contains(where: { $0.state == .waiting || $0.state == .interrupted }) {
          awaitingStart = false
        }
      }
    }
    if let request {
      let planned = try await executor.plan(request).map { item in
        var item = item
        item.privilege = privilege
        return item
      }
      try check(token)
      metadataWarning = false
      let history = items.filter { $0.state == .done || $0.state == .cancelled || $0.state == .skipped }.map(\.id)
      let historyIDs = Set(history)
      items.removeAll { historyIDs.contains($0.id) }
      items.append(contentsOf: planned)
      saveItems(planned, removing: history)
    }
    guard !paused, !awaitingStart || transferID != nil else { return }
    running = true
    bytesPerSecond = nil
    speedSamples = []
    var allChoice: SFTPConflictResolution.Choice?
    while operation == token, !cancelled, !Task.isCancelled, !paused,
      let index = items.firstIndex(where: { $0.state == .waiting && $0.privilege == privilege && (transferID == nil || $0.id == transferID) })
    {
      var transfer = items[index]
      transferredBytes[transfer.id] = 0
      speedSamples = []
      bytesPerSecond = nil
      items[index].state = .copying
      saveItems([items[index]])
      status("Copying " + (transfer.source as NSString).lastPathComponent)
      do {
        let exists = try await executor.destinationExists(for: transfer)
        try check(token)
        var choice = SFTPConflictResolution.Choice.replace
        if exists && (!transfer.isDirectory || !executor.mergesDirectories) {
          let canReplace = try await executor.canReplace(transfer)
          try check(token)
          transfer.replacementAllowed = canReplace
          if let allChoice, canReplace || allChoice != .replace {
            choice = allChoice
          } else {
            let resolution = resolveConflict(transfer)
            choice = resolution.choice
            if resolution.applyToAll { allChoice = choice }
          }
        }
        if transfer.replacementAllowed == false && choice == .replace { choice = .skip }
        // Modal conflict prompts can process disconnect/cancel events.
        try check(token)
        if choice == .cancel {
          cancel(owner: owner)
          throw CancellationError()
        }
        if choice == .skip {
          items[index].state = .skipped
          saveItems([items[index]])
          continue
        }
        let target: String
        if choice == .keepBoth {
          target = try await executor.availableDestination(for: transfer)
        } else {
          target = transfer.destination
        }
        try check(token)
        if target != transfer.destination {
          items[index].destination = target
          saveItems([items[index]])
        }
        speedSamples = [(ProcessInfo.processInfo.systemUptime, 0)]
        try await executor.copy(transfer, to: target, replace: exists && choice == .replace) {
          [weak self] value in
          guard let self, self.operation == token, !self.cancelled else { return }
          self.recordProgress(value, id: transfer.id)
          progress(value)
        }
        // A completed atomic copy stays done even if cancel arrived just after commit.
        guard operation == token else { break }
        if let copied = transferredBytes[transfer.id], transfer.countsProgress {
          items[index].size = copied
        }
        if executor.omittedMetadata { metadataWarning = true }
        items[index].state = .done
        if !oldFailures.isEmpty, let route = items[index].route { completed.insert(route) }
      } catch {
        guard operation == token else { break }
        items[index].state =
          error is LocalCopyCleanupError ? .failed :
          (error is CancellationError || cancelled || Task.isCancelled ? .cancelled : .failed)
        items[index].error = items[index].state == .cancelled ? nil : error.localizedDescription
      }
      saveItems([items[index]])
    }
  }

  private func check(_ token: UUID) throws {
    guard operation == token, !cancelled else { throw CancellationError() }
    try Task.checkCancellation()
  }
}
