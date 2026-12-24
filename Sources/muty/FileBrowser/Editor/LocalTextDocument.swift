import Foundation
import Darwin

enum LocalTextDocument {
    struct CreationDateError: LocalizedError {
        let cause: Error
        var errorDescription: String? {
            "Could not preserve the creation date. The original file is unchanged. Use Save Draft Locally to keep your edits."
        }
    }

    static func read(_ path: String) throws -> RemoteTextSnapshot {
        let (bytes, attributes) = try read(path, preview: false)
        return try RemoteTextSnapshot(bytes: bytes, attributes: attributes)
    }

    static func preview(_ path: String) throws -> TextPreviewContent {
        let (bytes, attributes) = try read(path, preview: true)
        return try TextPreviewContent(bytes: bytes, attributes: attributes)
    }

    private static func read(_ path: String, preview: Bool) throws -> (Data, SFTPAttributes) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw TextDocumentReadError.nonRegularFile }
        let limit = preview ? TextPreviewContent.limit : Int(RemoteTextSnapshot.maximumBytes)
        guard preview || info.st_size <= limit else { throw MutyError("The editor supports files up to 1 MiB.") }
        let bytes = try handle.read(upToCount: preview ? limit : limit + 1) ?? Data()
        let attributes = SFTPAttributes(size: preview ? UInt64(info.st_size) : UInt64(bytes.count), permissions: UInt32(info.st_mode), owner: info.st_uid, group: info.st_gid, modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9))
        return (bytes, attributes)
    }

    static func save(_ path: String, bytes: Data, expected: RemoteTextSnapshot, metadataWarning: () -> Void = {}) throws -> RemoteTextSnapshot {
        let latest = try read(path)
        let creationDate = try FileManager.default.attributesOfItem(atPath: path)[.creationDate] as? Date
        guard latest == expected else { throw RemoteTextConflict(latest: latest) }
        _ = try RemoteTextSnapshot(bytes: bytes, attributes: latest.attributes)
        let parent = (path as NSString).deletingLastPathComponent
        var template = Array((parent + "/.muty-editor-XXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temporary = String(cString: template)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); unlink(temporary) }
        try handle.write(contentsOf: bytes)
        if let owner = latest.attributes.owner, let group = latest.attributes.group {
            guard fchown(fd, owner, group) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
        }
        let sourceFD = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard sourceFD >= 0 else { throw POSIXError(.EIO) }
        defer { close(sourceFD) }
        var preserved = try SMBFileSupport.copyMetadata(from: sourceFD, to: fd, parent: parent,
                                                         flags: copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR))
        guard fchmod(fd, mode_t((latest.attributes.permissions ?? 0o600) & 0o7777)) == 0 else { throw POSIXError(.EACCES) }
        if let creationDate {
            do { if try !SMBFileSupport.preserveCreationDate(creationDate, at: temporary) { preserved = false } }
            catch { throw CreationDateError(cause: error) }
        }
        try handle.synchronize()
        let current = try read(path)
        guard current == expected else { throw RemoteTextConflict(latest: current) }
        guard rename(temporary, path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let saved = try read(path)
        if !preserved { metadataWarning() }
        return saved
    }
}
