import Foundation
import Darwin

struct PendingMoveCleanup {
    let clipboardID: UUID
    let source: String
    let target: String
    let sourceRemote: Bool
    let remoteDirectory: BrowserDirectory
    let sourceSnapshot: [String: BrowserFile]
    private(set) var targetSnapshot: [String: BrowserFile]?

    var notice: String { "Copy saved at " + target + ". Source cleanup incomplete at " + source + "." }

    func retry(using client: SFTPClient, sink: SFTPProgressSink, details: MoveProgress) throws {
        try remoteDirectory.checkRoute(using: client)
        guard let expected = targetSnapshot, try snapshotTarget(using: client, sink: sink) == expected else {
            throw MutyError("The saved copy changed or is missing. " + notice)
        }
        do {
            try removeSource(using: client, retry: true, sink: sink, details: details)
        } catch {
            throw MutyError(notice + " " + error.localizedDescription)
        }
    }

    static func snapshot(_ path: String, remote: Bool, client: SFTPClient, progress: (String) -> Void = { _ in }) throws -> [String: BrowserFile] {
        if remote { return try client.moveSourceSnapshot(path, progress: progress) }
        let entries = try SFTPMoveVerification.snapshot(URL(fileURLWithPath: path), progress: progress,
                                                       checkCancellation: client.checkCancellation)
        var snapshot: [String: BrowserFile] = [:]
        for entry in entries {
            guard snapshot.updateValue(entry, forKey: entry.path) == nil else {
                throw MutyError("Cannot safely verify filenames that differ only in Unicode normalization.")
            }
        }
        return snapshot
    }

    // Compare relative paths because Keep Both can change the root name.
    // Timestamps and directory sizes are not portable across filesystems.
    mutating func verifyCopy(using client: SFTPClient, sink: SFTPProgressSink) throws {
        let copy = try snapshotTarget(using: client, sink: sink)
        try Self.verifyStructure(sourceSnapshot, from: source, copy: copy, at: target, client: client)
        // Retry must match this metadata snapshot before deleting any remaining sources.
        targetSnapshot = copy
    }

    static func verifyStructure(_ sourceSnapshot: [String: BrowserFile], from source: String,
                                copy: [String: BrowserFile], at target: String, client: SFTPClient) throws {
        guard !copy.isEmpty else { throw MutyError("The saved copy is missing.") }
        let mismatch = MutyError("The saved copy differs from the source. The source was kept.")
        guard copy.count == sourceSnapshot.count else { throw mismatch }
        for entry in sourceSnapshot.values {
            try client.checkCancellation()
            let suffix = String(decoding: entry.path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
            guard let saved = copy[target + suffix], saved.isDirectory == entry.isDirectory else { throw mismatch }
            guard entry.isSymlink == saved.isSymlink else { throw mismatch }
            if entry.isSymlink {
                guard let target = entry.moveLinkTarget, saved.moveLinkTarget == target else { throw mismatch }
            } else if !entry.isDirectory {
                guard let size = entry.size, saved.size == size else { throw mismatch }
            }
        }
    }

    private var fileCount: Int { sourceSnapshot.values.reduce(0) { $0 + ($1.isDirectory ? 0 : 1) } }

    private func snapshotTarget(using client: SFTPClient, sink: SFTPProgressSink) throws -> [String: BrowserFile] {
        let total = fileCount
        var checked = 0
        sink.moveStep("Checking copy", path: target, count: 0, total: total)
        return try Self.snapshot(target, remote: !sourceRemote, client: client) { path in
            checked += 1
            sink.moveStep("Checking copy", path: path, count: checked, total: total)
        }
    }

    func removeSource(using client: SFTPClient, retry: Bool, sink: SFTPProgressSink,
                      details: MoveProgress?, started: () -> Void = {}) throws {
        // Also revalidate on retry, even if the user has since navigated elsewhere.
        try remoteDirectory.checkRoute(using: client)
        try client.checkCancellation()
        // Retry may start after a partial removal. Only count newly confirmed deletions.
        let total = retry ? nil : fileCount
        var deleted = 0
        sink.moveStep("Removing source", path: source, count: 0, total: total)
        for entry in sourceSnapshot.values where !entry.isDirectory {
            details?.update(entry.path, .removing)
        }
        func removed(_ path: String) {
            started()
            guard sourceSnapshot[path]?.isDirectory == false else { return }
            deleted += 1
            sink.moveStep("Removing source", path: path, count: deleted, total: total)
            details?.update(path, .done)
        }
        if sourceRemote {
            if try client.attributes(source) != nil {
                // A cancelled request may already have reached the server.
                started()
                try client.removeTree(source, expected: sourceSnapshot, progress: removed)
            }
        } else {
            try SFTPMoveVerification.remove(Array(sourceSnapshot.values), allowMissing: retry,
                                            checkCancellation: client.checkCancellation, progress: removed)
        }
    }
}

private extension SFTPProgressSink {
    func moveStep(_ phase: String, path: String, count: Int, total: Int?) {
        let counter: String
        if let total, total > 0, count <= total {
            counter = "\(count)/\(total) \(total == 1 ? "file" : "files") · "
        } else {
            counter = count == 0 ? "" : "\(count) \(count == 1 ? "file" : "files") · "
        }
        let name = (path as NSString).lastPathComponent
        update(name: "\(phase)… \(counter)\(name)", bytes: 1, total: nil, force: count == 0 || count == total)
    }
}

enum SFTPMoveVerification {
    static func snapshot(_ source: URL, depth: Int = 0, progress: (String) -> Void = { _ in },
                         checkCancellation: () throws -> Void) throws -> [BrowserFile] {
        try checkCancellation()
        guard depth < 128 else { throw MutyError("Folder nesting exceeds 128 levels.") }
        guard let entry = try inspect(source) else { throw POSIXError(.ENOENT) }
        if !entry.isDirectory { progress(entry.path) }
        var entries = [entry]
        if entry.isDirectory {
            for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                let child = source.appendingPathComponent(name, isDirectory: false)
                entries += try snapshot(child, depth: depth + 1, progress: progress, checkCancellation: checkCancellation)
            }
        }
        return entries
    }
    static func inspect(_ url: URL) throws -> BrowserFile? {
        let parent = url.deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath().path == parent.standardizedFileURL.path else {
            throw MutyError("The move parent became a symbolic link.")
        }
        guard let a = try SFTPClient.localAttributes(url.path) else { return nil }
        guard a.isRegular || a.isDirectory || a.isSymlink else { throw MutyError("Unsupported move source: " + url.path) }
        let target = a.isSymlink ? Data(try FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8) : nil
        return BrowserFile(name: url.lastPathComponent, path: url.path, isDirectory: a.isDirectory, isSymlink: a.isSymlink,
                           size: a.size, modified: a.modified, localIdentity: a.localIdentity, moveLinkTarget: target)
    }

    static func sameContents(_ source: String, _ target: String, size: UInt64,
                             checkCancellation: () throws -> Void) throws -> Bool {
        func openFile(_ path: String) throws -> FileHandle {
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
                throw POSIXError(.EINVAL)
            }
            return handle
        }
        let input = try openFile(source)
        defer { try? input.close() }
        let output = try openFile(target)
        defer { try? output.close() }
        var remaining = size
        while remaining > 0 {
            try checkCancellation()
            let count = Int(min(remaining, 262144))
            let matches = try autoreleasepool {
                guard let bytes = try input.read(upToCount: count), bytes.count == count else { return false }
                return try output.read(upToCount: count) == bytes
            }
            guard matches else { return false }
            remaining -= UInt64(count)
        }
        return true
    }

    static func remove(_ expected: [BrowserFile], allowMissing: Bool, checkCancellation: () throws -> Void,
                       verifyDestination: (BrowserFile) throws -> Void = { _ in }, progress: (String) -> Void) throws {
        for entry in expected.sorted(by: { $0.path.count > $1.path.count }) {
            try checkCancellation()
            try verifyDestination(entry)
            guard let current = try inspect(URL(fileURLWithPath: entry.path, isDirectory: entry.isDirectory)) else {
                if allowMissing { continue }
                throw POSIXError(.ENOENT)
            }
            // Samba may derive directory birth time from mtime, which changes as children are removed.
            let sameFolder = entry.isDirectory && current.localIdentity?.device == entry.localIdentity?.device &&
                current.localIdentity?.inode == entry.localIdentity?.inode && SMBFileSupport.isSMB(entry.path)
            guard current.localIdentity == entry.localIdentity || sameFolder,
                  current.isDirectory == entry.isDirectory, current.isSymlink == entry.isSymlink,
                  entry.isDirectory || (current.size == entry.size && current.modified == entry.modified &&
                                        current.moveLinkTarget == entry.moveLinkTarget) else {
                throw MutyError("The move source changed: " + entry.path)
            }
            // rmdir refuses newly added files instead of recursively deleting them.
            let result = entry.isDirectory ? Darwin.rmdir(entry.path) : Darwin.unlink(entry.path)
            if result != 0 {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                if allowMissing && code == .ENOENT { continue }
                throw POSIXError(code)
            }
            progress(entry.path)
        }
    }
}
