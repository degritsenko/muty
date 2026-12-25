import Foundation
import Darwin

enum SMBFileSupport {
    static func isSMB(_ path: String) -> Bool {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_fstypename) { bytes in
            bytes.prefix(while: { $0 != 0 }).elementsEqual("smbfs".utf8)
        }
    }

    private static func optionalMetadataDenied(_ code: Int32) -> Bool {
        code == EPERM || code == EACCES || code == ENOTSUP || code == EOPNOTSUPP
    }

    // Only the system provenance tag is disposable. Never silently drop a
    // resource fork, quarantine, user attributes, ACLs or permission bits.
    static func copyMetadata(from source: Int32, to target: Int32, parent: String,
                             flags: copyfile_flags_t) throws -> Bool {
        if fcopyfile(source, target, nil, flags) == 0 { return true }
        let failure = errno
        let provenance = Array("com.apple.provenance".utf8CString)
        var names = provenance
        guard optionalMetadataDenied(failure), isSMB(parent),
              flistxattr(source, &names, provenance.count, 0) == provenance.count,
              names == provenance else {
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        guard fcopyfile(source, target, nil, flags & ~copyfile_flags_t(COPYFILE_XATTR)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return false
    }

    static func preserveCreationDate(_ date: Date, at path: String) throws -> Bool {
        do {
            try FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: path)
            return true
        } catch {
            let outer = error as NSError
            let cause = outer.userInfo[NSUnderlyingErrorKey] as? NSError ?? outer
            guard cause.domain == NSPOSIXErrorDomain, optionalMetadataDenied(Int32(cause.code)),
                  isSMB(path) else { throw error }
            return false
        }
    }

    static func renameExclusive(_ source: String, _ target: String) throws {
        guard renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // Only muty staging paths may use this fallback. Never emulate a user
    // rename by copying and deleting the original on a shared volume.
    static func publishStagedCopy(_ source: String, to target: String, check: () throws -> Void) throws {
        let parent = (target as NSString).deletingLastPathComponent
        do { return try renameExclusive(source, target) }
        catch let error as POSIXError where error.code == .ENOTSUP || error.code == .EOPNOTSUPP {
            guard isSMB(parent) else { throw error }
        }
        var volume = stat()
        guard stat(parent, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let entries = try SFTPMoveVerification.snapshot(URL(fileURLWithPath: source), checkCancellation: check)
        guard entries.allSatisfy({ !$0.isSymlink && $0.localIdentity?.device == volume.st_dev }) else {
            throw MutyError("Cannot publish links or cross volumes on this share.")
        }
        var mayHavePartialCopy = false
        do {
            for entry in entries {
                try check()
                let path = target + String(decoding: entry.path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
                guard try SFTPMoveVerification.inspect(URL(fileURLWithPath: path)) == nil else { throw POSIXError(.EEXIST) }
                guard try SFTPMoveVerification.inspect(URL(fileURLWithPath: entry.path)) == entry else {
                    throw MutyError("The source or destination changed.")
                }
                let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
                guard copyfile(entry.path, path, nil, flags) == 0 else {
                    let failure = errno
                    if failure != EEXIST { mayHavePartialCopy = true }
                    throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
                }
                mayHavePartialCopy = true
            }
        } catch {
            guard mayHavePartialCopy else { throw error }
            throw LocalCopyCleanupError(path: target, cause: error, leftAtDestination: true)
        }
        try FileManager.default.removeItem(atPath: source)
    }
}
