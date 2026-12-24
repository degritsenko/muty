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
}

extension SMBFileSupport {
    // Called off the main thread. A check followed by plain rename would allow
    // another client to create a file in the gap and have it overwritten.
    static func renameExclusive(_ source: String, _ target: String,
                                check: () throws -> Void = {},
                                beforeRemoval: () throws -> Void = {}) throws {
        if renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 { return }
        let failure = errno
        try fallback(source, target, failure: failure, check: check, beforeRemoval: beforeRemoval)
    }

    static func fallback(_ source: String, _ target: String, failure: Int32,
                         check: () throws -> Void, beforeRemoval: () throws -> Void) throws {
        let parent = (target as NSString).deletingLastPathComponent
        guard failure == ENOTSUP || failure == EOPNOTSUPP, isSMB(parent) else {
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        var volume = stat()
        guard stat(parent, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let entries = try SFTPMoveVerification.snapshot(URL(fileURLWithPath: source), checkCancellation: check)
        guard entries.allSatisfy({ !$0.isSymlink && $0.localIdentity?.device == volume.st_dev }) else {
            throw MutyError("Cannot safely move links or cross volumes on this share. The source was kept.")
        }
        func destination(_ file: BrowserFile) -> String {
            target + String(decoding: file.path.utf8.dropFirst(source.utf8.count), as: UTF8.self)
        }
        var created = false
        do {
            for entry in entries {
                try check()
                let path = destination(entry)
                guard try SFTPMoveVerification.inspect(URL(fileURLWithPath: path)) == nil else { throw POSIXError(.EEXIST) }
                guard try SFTPMoveVerification.inspect(URL(fileURLWithPath: entry.path)) == entry else {
                    throw MutyError("The source or destination changed.")
                }
                let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
                guard copyfile(entry.path, path, nil, flags) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                created = true
            }
            let changed = MutyError("The destination changed.")
            let copy = try SFTPMoveVerification.snapshot(URL(fileURLWithPath: target), checkCancellation: check)
            let verified = Dictionary(copy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard verified.count == entries.count, copy.count == entries.count else { throw changed }
            for entry in entries {
                try check()
                let path = destination(entry)
                guard let saved = verified[BrowserFile.selectionID(path)],
                      saved.isDirectory == entry.isDirectory, !saved.isSymlink else { throw changed }
                if !entry.isDirectory { try compare(entry.path, path, check: check) }
            }
            try beforeRemoval()
            try SFTPMoveVerification.remove(entries, allowMissing: false, checkCancellation: check,
                                            validateCopy: { entry, current in
                guard let saved = verified[BrowserFile.selectionID(destination(entry))],
                      try SFTPMoveVerification.inspect(URL(fileURLWithPath: saved.path)) == saved else { throw changed }
                if !entry.isDirectory && current.modified != entry.modified {
                    try compare(entry.path, saved.path, check: check)
                }
            }, progress: { _ in })
        } catch {
            guard created else { throw error }
            throw MutyError("Rename incomplete. Check both paths before retrying.\n" + source + "\n" + target + "\n" + error.localizedDescription)
        }
    }

    private static func compare(_ source: String, _ target: String, check: () throws -> Void) throws {
        func reader(_ path: String) throws -> FileHandle {
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let a = try reader(source), b = try reader(target)
        defer { try? a.close(); try? b.close() }
        var first = stat(), second = stat()
        guard fstat(a.fileDescriptor, &first) == 0, fstat(b.fileDescriptor, &second) == 0,
              first.st_mode & S_IFMT == S_IFREG, first.st_nlink == 1,
              first.st_mode == second.st_mode, first.st_uid == second.st_uid, first.st_gid == second.st_gid,
              first.st_size == second.st_size else { throw MutyError("File attributes differ.") }
        var compared: Int64 = 0
        while true {
            try check()
            let data = try autoreleasepool { try a.read(upToCount: 262144) }
            guard try autoreleasepool(invoking: { try b.read(upToCount: 262144) }) == data else {
                throw MutyError("File contents differ.")
            }
            guard let data, !data.isEmpty else { break }
            compared += Int64(data.count)
        }
        guard compared == first.st_size else { throw MutyError("The file changed while being verified.") }
    }
}
