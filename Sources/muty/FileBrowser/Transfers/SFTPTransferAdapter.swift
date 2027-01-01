import Foundation
import Darwin

@MainActor
final class SFTPTransferAdapter: SFTPTransferExecuting {
  private let client: SFTPClient
  // The queue resolves one conflict at a time. Never persist approval across retries.
  private var replacement: (id: UUID, attributes: SFTPAttributes)?
  private(set) var omittedMetadata = false
  var mergesDirectories: Bool { !localOnly }
  private let localOnly: Bool
  private let validateDestination: ((String, Bool) throws -> Void)?
  init(client: SFTPClient, localOnly: Bool = false, validateDestination: ((String, Bool) throws -> Void)? = nil) {
    self.client = client; self.localOnly = localOnly; self.validateDestination = validateDestination
  }
  // APFS firmlinks can give one inode several paths without symlinks.
  nonisolated static func sameLocalItem(_ first: String, _ second: String) -> Bool {
    var a = stat(), b = stat()
    return stat(first, &a) == 0 && stat(second, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
  }
  nonisolated static func localItemContains(_ parent: String, _ item: String) -> Bool {
    var path = URL(fileURLWithPath: item).resolvingSymlinksInPath().path
    let parent = URL(fileURLWithPath: parent).resolvingSymlinksInPath().path
    while true {
      if path == parent || sameLocalItem(parent, path) { return true }
      if path == "/" { return false }
      path = (path as NSString).deletingLastPathComponent
    }
  }
  nonisolated static func validateLocalCopy(_ source: String, to target: String, directory: Bool) throws {
    guard URL(fileURLWithPath: source).resolvingSymlinksInPath().path != URL(fileURLWithPath: target).resolvingSymlinksInPath().path,
          !sameLocalItem(source, target) else { throw MutyError("An item cannot be copied onto itself.") }
    if directory, localItemContains(source, target) {
      throw MutyError("A folder cannot be copied into itself or its subfolders.")
    }
  }
  nonisolated static func localSourcePath(_ path: String, client: SFTPClient) throws -> String {
    let source = path as NSString
    return try BrowserFile.join(client.canonical(source.deletingLastPathComponent), source.lastPathComponent)
  }

  func setPaused(_ paused: Bool) { client.setPaused(paused) }
  func cancel() { client.cancel() }

  func plan(_ request: SFTPTransferRequest) async throws -> [SFTPTransfer] {
    let localOnly = localOnly
    return try await client.perform { client in
      switch request {
      case .upload(let files, let target):
        let target = localOnly ? try client.canonical(target) : target
        var jobs: [SFTPTransfer] = []
        func visit(_ source: URL, _ destination: String, _ depth: Int) throws {
          try client.checkCancellation()
          guard depth < 64, jobs.count < 100000 else {
            throw MutyError("Transfer is too large or deeply nested.")
          }
          let a = try source.resourceValues(forKeys: [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
          ])
          if !localOnly, a.isSymbolicLink == true {
            let parent = source.deletingLastPathComponent().resolvingSymlinksInPath()
            let path = try BrowserFile.join(parent.path, source.lastPathComponent)
            jobs.append(.init(kind: .upload, source: path, destination: destination, symbolicLink: true))
            return
          }
          if a.isDirectory == true {
            jobs.append(
              .init(
                kind: .uploadDirectory, source: localOnly ? try Self.localSourcePath(source.path, client: client) : source.resolvingSymlinksInPath().path,
                destination: destination, atomicDirectory: localOnly ? true : nil))
            if localOnly { return }
            for child in try FileManager.default.contentsOfDirectory(
              at: source, includingPropertiesForKeys: nil)
            {
              try visit(
                child, try BrowserFile.join(destination, child.lastPathComponent), depth + 1)
            }
          } else {
            guard a.isRegularFile == true || (localOnly && a.isSymbolicLink == true) else {
              throw MutyError("Only regular files can be copied.")
            }
            jobs.append(
              .init(
                kind: .upload, source: localOnly ? try Self.localSourcePath(source.path, client: client) : source.resolvingSymlinksInPath().path,
                destination: destination, size: a.fileSize.map { UInt64(max(0, $0)) }))
          }
        }
        for file in files {
          let destination = try BrowserFile.join(target, file.lastPathComponent)
          if localOnly, (try file.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true {
            try Self.validateLocalCopy(file.path, to: destination, directory: true)
          }
          try visit(file, destination, 0)
        }
        return jobs
      case .download(let files, let target):
        let target = localOnly ? try client.canonical(target) : target
        let volume = try URL(fileURLWithPath: target, isDirectory: true)
          .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let caseSensitive = volume.volumeSupportsCaseSensitiveNames == true
        var destinations = Set<String>()
        var jobs: [SFTPTransfer] = []
        func visit(_ inputSource: String, _ destination: String, _ depth: Int) throws {
          guard depth < 64, jobs.count < 100000, let a = try client.attributes(inputSource)
          else { throw MutyError("Unsupported file or excessive nesting: " + inputSource) }
          let key = caseSensitive ? destination : destination.folding(options: .caseInsensitive, locale: nil)
          guard destinations.insert(key).inserted else {
            throw MutyError("Multiple items map to the same local path: " + destination + ". Download them separately with different names.")
          }
          if !localOnly, a.isSymlink {
            jobs.append(.init(kind: .download, source: inputSource, destination: destination, symbolicLink: true))
            return
          }
          let source = localOnly ? try Self.localSourcePath(inputSource, client: client) : inputSource
          if a.isDirectory {
            let canonical = try client.canonical(source)
            guard canonical == source else {
              throw MutyError("Directory changed or is a symbolic link.")
            }
            jobs.append(.init(kind: .downloadDirectory, source: source, destination: destination, atomicDirectory: localOnly ? true : nil))
            if localOnly { return }
            for child in try client.list(source) {
              try visit(child.path, try BrowserFile.join(destination, child.name), depth + 1)
            }
            guard try client.canonical(source) == canonical else {
              throw MutyError("Directory changed while preparing transfer.")
            }
          } else {
            guard a.isRegular || a.isSymlink else {
              throw MutyError("Only regular files can be copied.")
            }
            jobs.append(.init(kind: .download, source: source, destination: destination, size: a.size))
          }
        }
        for file in files {
          let destination = try BrowserFile.join(target, file.name)
          if localOnly, file.isDirectory { try Self.validateLocalCopy(file.path, to: destination, directory: true) }
          try visit(file.path, destination, 0)
        }
        return jobs
      }
    }
  }
  func destinationExists(for transfer: SFTPTransfer) async throws -> Bool {
    try await client.perform { client in
      let upload = transfer.isUpload
      let directory = transfer.isDirectory
      if self.localOnly { return try client.attributes(transfer.destination) != nil }
      if upload {
        guard let a = try client.attributes(transfer.destination) else { return false }
        if a.isSymlink && !directory { return true }
        guard !a.isSymlink, a.isDirectory == directory else {
          throw MutyError("Destination has a different type or is a symbolic link.")
        }
        return true
      }
      guard let a = try SFTPClient.localAttributes(transfer.destination) else { return false }
      guard a.isDirectory == directory else {
        throw MutyError("Destination has a different type or is a symbolic link.")
      }
      return true
    }
  }
  func canReplace(_ transfer: SFTPTransfer) async throws -> Bool {
    replacement = nil
    if transfer.symbolicLink == true { return false }
    if transfer.isDirectory { return !localOnly }
    let remote = transfer.isUpload && !localOnly
    let snapshot = try await client.perform { client in
      try remote ? client.attributes(transfer.destination) : SFTPClient.localAttributes(transfer.destination)
    }
    guard let snapshot, snapshot.isRegular, snapshot.size != nil, snapshot.modified != nil else { return false }
    replacement = (transfer.id, snapshot)
    return true
  }
  func availableDestination(for transfer: SFTPTransfer) async throws -> String {
    try await client.perform { client in
      let upload = transfer.isUpload
      let path = transfer.destination as NSString
      let ext = path.pathExtension
      let base = ext.isEmpty ? transfer.destination : path.deletingPathExtension
      var n = 1
      while true {
        try client.checkCancellation()
        let candidate = base + " Copy " + String(n) + (ext.isEmpty ? "" : "." + ext)
        let exists =
          upload || self.localOnly
          ? try client.attributes(candidate) != nil
          : try SFTPClient.localAttributes(candidate) != nil
        if !exists { return candidate }
        n += 1
      }
    }
  }
  func copy(
    _ transfer: SFTPTransfer, to target: String, replace: Bool,
    progress: @escaping @MainActor (SFTPProgress) -> Void
  ) async throws {
    let validateDestination = validateDestination
    let remoteTarget = !localOnly && transfer.isUpload
    let checkReplacement = localOnly || (replace && !transfer.isDirectory)
    if checkReplacement { try validateDestination?(target, remoteTarget) }
    let expected = replacement?.id == transfer.id ? replacement?.attributes : nil
    replacement = nil
    let localOnly = localOnly
    let sink = SFTPProgressSink(publish: progress)
    let report: (String, UInt64, UInt64?) -> Void = { sink.update(name: $0, bytes: $1, total: $2) }
    omittedMetadata = try await client.perform { client in
      let target = localOnly ? try BrowserFile.join(client.canonical((target as NSString).deletingLastPathComponent), (target as NSString).lastPathComponent) : target
      if localOnly, try client.attributes(transfer.source)?.isSymlink == false {
        try Self.validateLocalCopy(transfer.source, to: target, directory: transfer.isDirectory)
      }
      let beforeCommit = {
        guard replace else { return }
        try DispatchQueue.main.sync { try validateDestination?(target, remoteTarget) }
        let current = try remoteTarget ? client.attributes(target) : SFTPClient.localAttributes(target)
        guard let expected, current == expected else {
          throw MutyError("Destination changed during transfer. Replacement cancelled: " + target)
        }
        try client.checkCancellation()
      }
      let upload = transfer.isUpload
      if upload {
        if localOnly { try client.validateDirectoryAncestors(transfer.source) }
        else {
          let parent = URL(fileURLWithPath: transfer.source, isDirectory: false).deletingLastPathComponent()
          guard parent.resolvingSymlinksInPath().path == parent.path,
                let attrs = try SFTPClient.localAttributes(transfer.source),
                attrs.isSymlink == (transfer.symbolicLink == true), attrs.isDirectory == transfer.isDirectory
          else { throw MutyError("Source changed: " + transfer.source) }
        }
        try client.validateDirectoryAncestors(target)
      } else {
        try client.validateDirectoryAncestors(transfer.source)
        if localOnly { try client.validateDirectoryAncestors(target) }
        else {
          guard let attrs = try client.attributes(transfer.source),
                attrs.isSymlink == (transfer.symbolicLink == true), attrs.isDirectory == transfer.isDirectory
          else { throw MutyError("Source changed: " + transfer.source) }
          let parent = URL(fileURLWithPath: (target as NSString).deletingLastPathComponent)
          guard parent.resolvingSymlinksInPath().path == parent.path else {
            throw MutyError("Destination path changed to a symbolic link.")
          }
        }
      }
      if localOnly {
        let copyingFolder = transfer.atomicDirectory == true
        var filesCopied = 0
        if copyingFolder { sink.update(name: transfer.source, bytes: 0, total: nil, filesCopied: 0) }
        try client.upload(URL(fileURLWithPath: transfer.source), to: target, replace: replace, beforeCommit: beforeCommit, localFileCopied: { path, bytes in
          guard copyingFolder else { return }
          filesCopied += 1
          sink.update(name: path, bytes: bytes, total: nil, filesCopied: filesCopied, force: true)
        }, progress: { name, bytes, total in
          sink.update(name: name, bytes: bytes, total: total, filesCopied: copyingFolder ? filesCopied : nil)
        })
        return client.omittedMetadata
      }
      switch transfer.kind {
      case .upload:
        try client.upload(
          URL(fileURLWithPath: transfer.source), to: target, replace: replace, beforeCommit: beforeCommit, progress: report)
      case .download:
        try client.download(
          transfer.source, to: URL(fileURLWithPath: target), replace: replace, beforeCommit: beforeCommit, progress: report)
      case .uploadDirectory:
        if let attributes = try client.attributes(target) {
          guard attributes.isDirectory, !attributes.isSymlink else {
            throw MutyError("Destination changed or became a symbolic link.")
          }
        } else {
          try client.mkdir(target)
        }
      case .downloadDirectory:
        let url = URL(fileURLWithPath: target)
        if FileManager.default.fileExists(atPath: target) {
          let attributes = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
          guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
            throw MutyError("Destination changed or became a symbolic link.")
          }
        } else {
          try FileManager.default.createDirectory(
            atPath: target, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        }
      }
      return false
    }
  }
}

// Called on the protocol queue; throttle UI publication for large transfers.
final class SFTPProgressSink: @unchecked Sendable {
  private var last = Date.distantPast
  private let publish: @MainActor (SFTPProgress) -> Void
  init(publish: @escaping @MainActor (SFTPProgress) -> Void) { self.publish = publish }
  func update(name: String, bytes: UInt64, total: UInt64?, filesCopied: Int? = nil, force: Bool = false) {
    guard force || bytes == 0 || bytes == total || Date().timeIntervalSince(last) >= 0.05 else { return }
    last = Date()
    DispatchQueue.main.async { [publish] in
      publish(SFTPProgress(name: name, bytes: bytes, total: total, filesCopied: filesCopied))
    }
  }
}
