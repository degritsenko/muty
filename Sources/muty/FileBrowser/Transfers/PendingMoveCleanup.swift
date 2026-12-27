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

    func retry(using client: SFTPClient, progress: (String) -> Void) throws {
        try remoteDirectory.checkRoute(using: client)
        guard let expected = targetSnapshot, try snapshotTarget(using: client) == expected else {
            throw MutyError("The saved copy changed or is missing. " + notice)
        }
        do {
            try verifyContents(expected, using: client, retry: true)
            try removeSource(using: client, retry: true, progress: progress)
        } catch {
            throw MutyError(notice + " " + error.localizedDescription)
        }
    }

    static func snapshot(_ path: String, remote: Bool, client: SFTPClient) throws -> [String: BrowserFile] {
        if remote { return try client.moveSourceSnapshot(path) }
        let entries = try SFTPMoveVerification.snapshot(URL(fileURLWithPath: path),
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
    mutating func verifyCopy(using client: SFTPClient) throws {
        let copy = try snapshotTarget(using: client)
        try Self.verifyStructure(sourceSnapshot, from: source, copy: copy, at: target, client: client)
        try verifyContents(copy, using: client)
        // Only a verified target may authorize a later cleanup retry.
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

    private func verifyContents(_ copy: [String: BrowserFile], using client: SFTPClient, retry: Bool = false) throws {
        for entry in sourceSnapshot.values where !entry.isDirectory && !entry.isSymlink {
            try client.checkCancellation()
            let suffix = String(decoding: entry.path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
            let destination = target + suffix
            if retry {
                let current = try sourceRemote ? client.attributes(entry.path) : SFTPClient.localAttributes(entry.path)
                if current == nil { continue }
            }
            guard let size = copy[destination]?.size else { throw MutyError("Cannot verify the saved file size.") }
            try client.verifyMove(local: sourceRemote ? destination : entry.path,
                                  remote: sourceRemote ? entry.path : destination, size: size)
        }
        guard try snapshotTarget(using: client) == copy else { throw MutyError("The saved copy changed during verification.") }
    }

    private func snapshotTarget(using client: SFTPClient) throws -> [String: BrowserFile] {
        try Self.snapshot(target, remote: !sourceRemote, client: client)
    }

    func removeSource(using client: SFTPClient, retry: Bool, progress: (String) -> Void) throws {
        // Also revalidate on retry, even if the user has since navigated elsewhere.
        try remoteDirectory.checkRoute(using: client)
        try client.checkCancellation()
        if sourceRemote {
            if try client.attributes(source) != nil {
                try client.removeTree(source, expected: sourceSnapshot, progress: progress)
            }
        } else {
            try SFTPMoveVerification.remove(Array(sourceSnapshot.values), allowMissing: retry,
                                            checkCancellation: client.checkCancellation, progress: progress)
        }
    }
}

enum SFTPMoveVerification {
    static func snapshot(_ source: URL, depth: Int = 0,
                         checkCancellation: () throws -> Void) throws -> [BrowserFile] {
        try checkCancellation()
        guard depth < 128 else { throw MutyError("Folder nesting exceeds 128 levels.") }
        guard let entry = try inspect(source) else { throw POSIXError(.ENOENT) }
        var entries = [entry]
        if entry.isDirectory {
            for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                let child = source.appendingPathComponent(name, isDirectory: false)
                entries += try snapshot(child, depth: depth + 1, checkCancellation: checkCancellation)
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
