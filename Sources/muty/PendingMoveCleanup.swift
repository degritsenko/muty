import Foundation
import Darwin

struct PendingMoveCleanup {
    let clipboardID: UUID
    let source: String
    let target: String
    let sourceRemote: Bool
    let sourceSnapshot: [String: BrowserFile]
    private(set) var targetSnapshot: [String: BrowserFile]?

    var notice: String { "Copy saved at " + target + ". Source cleanup incomplete at " + source + "." }

    func retry(using client: SFTPClient, progress: (String) -> Void) throws {
        guard let expected = targetSnapshot, try snapshotTarget(using: client) == expected else {
            throw MutyError("The saved copy changed or is missing. " + notice)
        }
        do {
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
        guard !copy.isEmpty else { throw MutyError("The saved copy is missing.") }
        let mismatch = MutyError("The saved copy differs from the source. The source was kept.")
        guard copy.count == sourceSnapshot.count else { throw mismatch }
        for entry in sourceSnapshot.values {
            try client.checkCancellation()
            let suffix = String(decoding: entry.path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
            guard let saved = copy[target + suffix], saved.isDirectory == entry.isDirectory else { throw mismatch }
            if !entry.isDirectory {
                guard let size = entry.size, saved.size == size else { throw mismatch }
            }
        }
        // Only a verified target may authorize a later cleanup retry.
        targetSnapshot = copy
    }

    private func snapshotTarget(using client: SFTPClient) throws -> [String: BrowserFile] {
        try Self.snapshot(target, remote: !sourceRemote, client: client)
    }

    func removeSource(using client: SFTPClient, retry: Bool, progress: (String) -> Void) throws {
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

private enum SFTPMoveVerification {
    static func snapshot(_ source: URL, depth: Int = 0,
                         checkCancellation: () throws -> Void) throws -> [BrowserFile] {
        try checkCancellation()
        guard depth < 128 else { throw MutyError("Folder nesting exceeds 128 levels.") }
        guard FileManager.default.fileExists(atPath: source.path) else { return [] }
        guard source.resolvingSymlinksInPath().path == source.standardizedFileURL.path else { throw MutyError("The move source became a symbolic link.") }
        let attrs = try source.resourceValues(forKeys: [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
        ])
        guard attrs.isSymbolicLink == false, attrs.isDirectory == true || attrs.isRegularFile == true else {
            throw MutyError("The move source changed: " + source.path)
        }
        let entry = BrowserFile(name: source.lastPathComponent, path: source.path,
                                isDirectory: attrs.isDirectory == true, isSymlink: false,
                                size: attrs.fileSize.map { UInt64($0) }, modified: attrs.contentModificationDate)
        var entries = [entry]
        if entry.isDirectory {
            for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                entries += try snapshot(child, depth: depth + 1, checkCancellation: checkCancellation)
            }
        }
        return entries
    }
    static func remove(_ expected: [BrowserFile], allowMissing: Bool, checkCancellation: () throws -> Void,
                       progress: (String) -> Void) throws {
        for entry in expected.sorted(by: { $0.path.count > $1.path.count }) {
            try checkCancellation()
            let source = URL(fileURLWithPath: entry.path)
            guard source.resolvingSymlinksInPath().path == source.standardizedFileURL.path else { throw MutyError("The move source became a symbolic link.") }
            let attrs: URLResourceValues
            do {
                attrs = try source.resourceValues(forKeys: [
                    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
                ])
            } catch let error as NSError where allowMissing && error.domain == NSCocoaErrorDomain &&
                (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) {
                continue
            }
            guard attrs.isSymbolicLink == false, (attrs.isDirectory == true) == entry.isDirectory,
                  entry.isDirectory || (attrs.isRegularFile == true && attrs.fileSize.map { UInt64($0) } == entry.size &&
                                        attrs.contentModificationDate == entry.modified) else {
                throw MutyError("The move source changed: " + entry.path)
            }
            try checkCancellation()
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
