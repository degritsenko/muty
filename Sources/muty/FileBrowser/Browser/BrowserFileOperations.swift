import Darwin
import Foundation

enum BrowserFileOperations {
    enum NameChange: Sendable {
        case create(directory: Bool)
        case rename(source: String)

        func performLocal(target: String) throws {
            try Task.checkCancellation()
            switch self {
            case .create(let directory):
                if directory {
                    guard Darwin.mkdir(target, 0o700) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                } else {
                    let fd = open(target, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    guard close(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                }
            case .rename(let source):
                guard renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }

        func performRemote(_ channel: SFTPClient, in directory: BrowserDirectory, target: String, name: String) throws {
            try BrowserDirectory.checkRoute(directory.logicalPath, expected: directory.canonicalPath, client: channel)
            try BrowserFileOperations.performRemoteNameChange(channel, target: target, name: name) {
                switch self {
                case .create(let folder):
                    if folder { try channel.mkdir(target) }
                    else { try channel.createFile(target) }
                case .rename(let source):
                    try channel.rename(source, target)
                }
            }
        }
    }

    static func itemNameError(_ error: Error, name: String) -> Error {
        let failure = error as NSError
        if (failure.domain == NSPOSIXErrorDomain && failure.code == Int(EEXIST)) ||
            (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteFileExistsError) {
            return MutyError("An item named “" + name + "” already exists. Choose a different name.")
        }
        return error
    }

    private static func performRemoteNameChange(_ client: SFTPClient, target: String, name: String,
                                                          operation: () throws -> Void) throws {
        let conflict = MutyError("An item named “" + name + "” already exists. Choose a different name.")
        guard try client.attributes(target) == nil else { throw conflict }
        do { try operation() }
        catch let failure as SFTPStatus {
            if failure.code == 11 || (failure.code == 4 && (try? client.attributes(target)) != nil) {
                throw conflict
            }
            throw failure
        }
    }

    static func changeLocalPermissions(_ file: BrowserFile, permissions: UInt32) async throws {
        try Task.checkCancellation()
        let fd = open(file.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let identity = LocalFileIdentity(device: info.st_dev, inode: info.st_ino,
            birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec)
        guard !file.isSymlink, identity == file.localIdentity else {
            throw MutyError("The item changed. Refresh the directory.")
        }
        try Task.checkCancellation()
        guard fchmod(fd, mode_t(permissions)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func trash(_ files: [BrowserFile]) throws {
        for file in files {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: file.path), resultingItemURL: nil)
        }
    }

    static func deletePermanently(_ files: [BrowserFile], client: SFTPClient) throws {
        for file in files { try client.removeTree(file.path, confirmed: file) }
    }

    static func removeRemote(_ files: [BrowserFile], in directory: BrowserDirectory, client: SFTPClient,
                             useServerRemoval: Bool, elevate: Bool, password: String?, progress: SFTPProgressSink) throws {
        try BrowserDirectory.checkRoute(directory.logicalPath, expected: directory.canonicalPath, client: client)
        for file in files {
            if useServerRemoval, file.isDirectory, !file.isSymlink {
                progress.update(name: file.path, bytes: 0, total: nil)
                if try client.removeDirectoryViaSSH(file.path,
                                                    elevate: elevate, sudoPassword: password) {
                    continue
                }
            }
            try client.removeTree(file.path, confirmed: file) { progress.update(name: $0, bytes: 1, total: nil) }
        }
    }
}
