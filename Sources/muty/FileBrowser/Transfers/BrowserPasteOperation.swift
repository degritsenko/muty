import Foundation
import Darwin
import Observation

@MainActor @Observable
final class MoveProgress {
    private(set) var items: [SFTPTransfer] = []
    private(set) var pendingFolders: Int
    @ObservationIgnored private var indices: [Data: Int] = [:]
    private let kind: SFTPTransfer.Kind

    init(files: [BrowserFile], sourceRemote: Bool) {
        kind = sourceRemote ? .download : .upload
        pendingFolders = files.filter(\.isDirectory).count
        for file in files where !file.isDirectory { add(file.path) }
    }

    private func add(_ path: String) {
        indices[Data(path.utf8)] = items.count
        items.append(SFTPTransfer(kind: kind, source: path, destination: ""))
    }

    func register(_ paths: [String], source: String, target: String, directory: Bool) {
        if directory { pendingFolders -= 1 }
        for path in paths {
            if directory { add(path) }
            guard let index = indices[Data(path.utf8)] else { continue }
            items[index].destination = target + String(decoding: path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
        }
    }

    nonisolated func update(_ path: String, _ state: SFTPTransfer.State) {
        DispatchQueue.main.async {
            guard let index = self.indices[Data(path.utf8)] else { return }
            self.items[index].state = state
        }
    }
}

/// Captures the destination before navigation can change either pane.
/// File I/O runs on the SFTP client's serial queue.
struct BrowserPasteOperation {
    private typealias MoveConflictKind = BrowserTransferConflicts.MoveConflictKind
    private typealias MoveConflictChoice = BrowserTransferConflicts.MoveConflictChoice

    let clipboard: BrowserClipboard.Snapshot
    let directory: BrowserDirectory
    let remote: Bool
    let localOnly: Bool
    let sink: SFTPProgressSink
    let move: MoveProgress?
    let validateEditors: @MainActor ([String], String) throws -> Void
    let recordMove: @MainActor () -> Void
    let completeMove: @MainActor (BrowserFile) -> Void
    let reportFailure: @MainActor (PendingMoveCleanup?, String) -> Void

    var action: String { clipboard.cut ? "Moving" : "Copying" }
    var crossPaneMove: Bool { clipboard.cut && !localOnly && clipboard.remote != remote }
    private var destination: String { directory.canonicalPath }

    func perform(_ client: SFTPClient) throws -> Int {
        var movedFiles = 0
        let report: (String, UInt64, UInt64?) -> Void = { name, bytes, total in
            sink.update(name: (crossPaneMove ? "Copying" : action) + "… " + name, bytes: bytes, total: total)
        }
        var moveChoices: [MoveConflictKind: MoveConflictChoice] = [:]
        let localSMBMove = clipboard.cut && !localOnly && !clipboard.remote && !remote &&
            (SMBFileSupport.isSMB(destination) || SMBFileSupport.isSMB(clipboard.sourceDirectory.canonicalPath))
        for file in clipboard.files {
            try client.checkCancellation()
            try directory.checkRoute(using: client)
            if clipboard.remote { try clipboard.sourceDirectory.checkRoute(using: client) }
            report(file.path, 0, nil)
            var target = try BrowserFile.join(destination, file.name)
            if (localOnly || clipboard.remote == remote), file.isDirectory,
               target.hasPrefix(file.path + "/") {
                throw MutyError("A folder cannot be pasted into itself or its subfolders.")
            }
            let exists: (String) throws -> Bool = { path in
                if remote || self.localOnly { return try client.attributes(path) != nil }
                return try SFTPClient.localAttributes(path) != nil
            }
            if clipboard.cut && (localOnly || clipboard.remote == remote) && target == file.path { continue }
            if localSMBMove, try exists(target) {
                target = try self.availableCopyDestination(target, exists: exists)
            }
            if (localOnly && clipboard.cut) || localSMBMove {
                if try self.moveLocalItem(file.path, to: target, client: client, report: report, choices: &moveChoices) {
                    DispatchQueue.main.async { completeMove(file) }
                }
                continue
            }
            if try exists(target) {
                target = try self.availableCopyDestination(target, exists: exists)
            }
            var moveSnapshot: [String: BrowserFile] = [:]
            if crossPaneMove {
                sink.update(name: "Preparing move… " + file.path, bytes: 0, total: nil)
                moveSnapshot = try PendingMoveCleanup.snapshot(file.path, remote: clipboard.remote, client: client) { path in
                    sink.update(name: "Scanning… " + path, bytes: 1, total: nil)
                }
                guard !moveSnapshot.isEmpty else { throw MutyError("The move source is missing: " + file.path) }
            }
            let paths = moveSnapshot.values.filter { !$0.isDirectory }.map(\.path)
            if let move {
                let sorted = paths.sorted()
                let destination = target
                DispatchQueue.main.async {
                    move.register(sorted, source: file.path, target: destination, directory: file.isDirectory)
                }
            }
            if localOnly {
                try SFTPTransferAdapter.validateLocalCopy(file.path, to: target, directory: file.isDirectory)
                try client.upload(URL(fileURLWithPath: file.path), to: target, replace: false, progress: report)
            } else if clipboard.remote && remote && clipboard.cut {
                try clipboard.sourceDirectory.checkRoute(using: client)
                try directory.checkRoute(using: client)
                try client.rename(file.path, target)
            } else if !clipboard.remote && !remote {
                if clipboard.cut { try FileManager.default.moveItem(atPath: file.path, toPath: target) }
                else { try FileManager.default.copyItem(atPath: file.path, toPath: target) }
            } else {
                try transfer(file, to: target, client: client, report: report)
                if clipboard.cut {
                    try cleanUpSource(file, target: target, snapshot: moveSnapshot, client: client)
                }
            }
            if clipboard.cut {
                movedFiles += paths.count
                DispatchQueue.main.sync { recordMove() }
                DispatchQueue.main.async { completeMove(file) }
            }
        }
        return movedFiles
    }

    private func transfer(_ file: BrowserFile, to target: String, client: SFTPClient,
                          report: @escaping (String, UInt64, UInt64?) -> Void) throws {
        if !clipboard.remote {
            try client.upload(URL(fileURLWithPath: file.path), to: target, replace: false, fileStage: move?.update, progress: report)
        } else if !remote {
            try client.download(file.path, to: URL(fileURLWithPath: target), replace: false, fileStage: move?.update, progress: report)
        } else if try !client.copyRemote(file.path, to: target, progress: report) {
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("muty-paste-" + UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let temporary = staging.appendingPathComponent("item", isDirectory: file.isDirectory)
            try client.download(file.path, to: temporary, replace: false, progress: report)
            try client.upload(temporary, to: target, replace: false, progress: report)
        }
    }

    private func cleanUpSource(_ file: BrowserFile, target: String, snapshot: [String: BrowserFile],
                               client: SFTPClient) throws {
        var cleanup = PendingMoveCleanup(clipboardID: clipboard.id, source: file.path, target: target,
                                      sourceRemote: clipboard.remote,
                                      remoteDirectory: clipboard.remote ? clipboard.sourceDirectory : directory,
                                      sourceSnapshot: snapshot)
        var sourceCleanupStarted = false
        do {
            try cleanup.verifyCopy(using: client, sink: sink)
            try client.checkCancellation()
            try cleanup.removeSource(using: client, retry: false, sink: sink, details: move) {
                sourceCleanupStarted = true
            }
        } catch {
            let cancelled = (try? client.checkCancellation()) == nil || error is CancellationError
            if cancelled && !sourceCleanupStarted {
                DispatchQueue.main.sync {
                    reportFailure(nil, "Move cancelled. The copy was saved and the source was kept.")
                }
                throw CancellationError()
            }
            let message = cancelled ? "Move cancelled. " + cleanup.notice : cleanup.notice + " " + error.localizedDescription
            DispatchQueue.main.sync { reportFailure(cleanup, message) }
            throw MutyError(message)
        }
    }

    private func availableCopyDestination(_ path: String, exists: (String) throws -> Bool) throws -> String {
        let source = URL(fileURLWithPath: path)
        let parent = source.deletingLastPathComponent().path
        let name = source.lastPathComponent
        for index in 1...10_000 {
            let suffix = index == 1 ? "_copy" : "_copy_\(index)"
            let candidateName = name + suffix
            let candidate = try BrowserFile.join(parent, candidateName)
            if try !exists(candidate) { return candidate }
        }
        throw MutyError("Could not choose a free copy name for " + name)
    }

    private struct MoveIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let type: mode_t

        static func read(_ path: String) throws -> Self? {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return Self(device: info.st_dev, inode: info.st_ino, type: info.st_mode & S_IFMT)
        }
    }

    private func moveLocalItem(_ source: String, to destination: String, client: SFTPClient,
                               report: (String, UInt64, UInt64?) -> Void,
                               choices: inout [MoveConflictKind: MoveConflictChoice], depth: Int = 0) throws -> Bool {
        guard depth < 64 else { throw MutyError("Folder nesting exceeds 64 levels.") }
        try client.checkCancellation()
        guard let sourceID = try MoveIdentity.read(source) else { throw POSIXError(.ENOENT) }
        let directory = sourceID.type == S_IFDIR
        if source == destination { return false }
        if directory { try SFTPTransferAdapter.validateLocalCopy(source, to: destination, directory: true) }
        report(source, 0, nil)
        var target = destination
        var replacementID: MoveIdentity?
        if let targetID = try MoveIdentity.read(destination) {
            let sameVolume = sourceID.device == targetID.device
            let canMerge = sameVolume && directory && targetID.type == S_IFDIR
            let canReplace = sameVolume && sourceID != targetID && sourceID.type == S_IFREG && targetID.type == S_IFREG
            let kind: MoveConflictKind = canMerge ? .folders : canReplace ? .files : .other
            let choice: MoveConflictChoice
            if let remembered = choices[kind] {
                choice = remembered
            } else {
                let resolution = DispatchQueue.main.sync { BrowserTransferConflicts.resolveMoveConflict(destination, kind: kind) }
                choice = resolution.choice
                if resolution.applyToAll { choices[kind] = choice }
            }
            try client.checkCancellation()
            guard try MoveIdentity.read(source) == sourceID, try MoveIdentity.read(destination) == targetID else {
                throw MutyError("The source or destination changed. Select the items and try again.")
            }
            switch choice {
            case .skip: return false
            case .cancel: throw CancellationError()
            case .keepBoth:
                target = try availableCopyDestination(destination) { try MoveIdentity.read($0) != nil }
            case .replace: replacementID = targetID
            case .merge:
                for name in try FileManager.default.contentsOfDirectory(atPath: source).sorted() {
                    guard try MoveIdentity.read(source) == sourceID, try MoveIdentity.read(destination) == targetID else {
                        throw MutyError("A folder changed during the move. Try again.")
                    }
                    _ = try moveLocalItem(BrowserFile.join(source, name), to: BrowserFile.join(destination, name),
                                          client: client, report: report, choices: &choices, depth: depth + 1)
                }
                try client.checkCancellation()
                return try DispatchQueue.main.sync {
                    try validateEditors([source], "moving")
                    guard try MoveIdentity.read(source) == sourceID else { throw MutyError("The source folder changed.") }
                    if rmdir(source) == 0 { return true }
                    if errno == ENOTEMPTY { return false }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        if !directory { try SFTPTransferAdapter.validateLocalCopy(source, to: target, directory: false) }
        let finalTarget = target
        let expectedTarget = replacementID
        let replacing = expectedTarget != nil
        let renamed = try DispatchQueue.main.sync {
            try validateEditors(replacing ? [source, finalTarget] : [source], "moving or replacing")
            guard try MoveIdentity.read(source) == sourceID else { throw MutyError("The source changed.") }
            if let expectedTarget, try MoveIdentity.read(finalTarget) != expectedTarget { throw MutyError("The destination changed.") }
            let result = replacing ? Darwin.rename(source, finalTarget) : renamex_np(source, finalTarget, UInt32(RENAME_EXCL))
            guard result == 0 else {
                let failure = errno
                if failure == EXDEV && !replacing { return false }
                if !replacing && (failure == ENOTSUP || failure == EOPNOTSUPP) {
                    throw MutyError("This volume can’t safely move “\((source as NSString).lastPathComponent)” without risking an overwrite. Copy it first, then verify the copy before removing the original.")
                }
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            recordMove()
            return true
        }
        if !renamed {
            try moveAcrossVolumes(source, to: finalTarget, expected: sourceID, client: client, report: report)
            DispatchQueue.main.sync { recordMove() }
        }
        return true
    }

    private func moveAcrossVolumes(_ source: String, to target: String, expected: MoveIdentity,
                                   client: SFTPClient, report: (String, UInt64, UInt64?) -> Void) throws {
        let local = client.localTransferClient()
        let parent = (source as NSString).deletingLastPathComponent
        guard source != "/", try MoveIdentity.read(parent)?.device == expected.device else {
            throw MutyError("A mounted volume itself cannot be moved. Select its contents instead.")
        }
        let original = try PendingMoveCleanup.snapshot(source, remote: false, client: local)
        guard try MoveIdentity.read(source) == expected,
              original.values.allSatisfy({ $0.localIdentity?.device == expected.device }) else {
            throw MutyError("The source changed or contains another mounted volume.")
        }
        try local.upload(URL(fileURLWithPath: source), to: target, replace: false, progress: report)

        var removing = false
        do {
            let copy = try PendingMoveCleanup.snapshot(target, remote: false, client: local)
            try PendingMoveCleanup.verifyStructure(original, from: source, copy: copy, at: target, client: local)
            let current = try PendingMoveCleanup.snapshot(source, remote: false, client: local)
            if current != original {
                let changed = MutyError("The source changed during the copy.")
                guard SMBFileSupport.isSMB(source), current.count == original.count else { throw changed }
                // SMB can refresh cached timestamps when a file is opened for reading.
                for (path, entry) in original where current[path] != entry {
                    guard let latest = current[path], latest.id == entry.id,
                          latest.isDirectory == entry.isDirectory, !entry.isSymlink, !latest.isSymlink,
                          let identity = entry.localIdentity, latest.localIdentity == identity else { throw changed }
                    if entry.isDirectory { continue }
                    let saved = target + String(decoding: path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
                    guard let size = entry.size, latest.size == size,
                          try SFTPMoveVerification.sameContents(path, saved, size: size,
                                                               checkCancellation: local.checkCancellation) else { throw changed }
                }
            }
            try DispatchQueue.main.sync { try validateEditors([source, target], "moving") }
            try self.directory.checkRoute(using: local)
            try clipboard.sourceDirectory.checkRoute(using: local)
            try SFTPMoveVerification.remove(Array(current.values), allowMissing: false,
                checkCancellation: local.checkCancellation, verifyDestination: { entry in
                    let path = target + String(decoding: entry.path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
                    guard let saved = copy[path], try SFTPMoveVerification.inspect(URL(fileURLWithPath: path)) == saved else {
                        throw MutyError("The destination changed during the move.")
                    }
                }, progress: { path in
                    removing = true
                    report(path, 1, nil)
                })
        } catch {
            let status = removing ? "Source cleanup incomplete." : "Source kept."
            let message = "Copied to " + target + ". " + status + " " + error.localizedDescription
            DispatchQueue.main.sync { reportFailure(nil, message) }
            if error is CancellationError { throw error }
            throw MutyError(message)
        }
    }
}
