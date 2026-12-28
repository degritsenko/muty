import Foundation
import Darwin
import CLibSSH

// Prepare and verify a replacement before touching the file or the vault.
struct SSHKeyReplacement {
    let source: URL
    private let original: Data
    private let replacement: Data
    let details: SSHKeyLibrary.Details

    init(source: URL, expected: SSHKeyLibrary.Details, current: String?, new: String?) throws {
        self.source = source
        guard expected.protected == (current != nil), current != nil || new != nil else {
            throw MutyError("The key protection changed. Reopen SSH Keys.")
        }
        for value in [current, new].compactMap({ $0 }) {
            guard !value.isEmpty, !value.utf8.contains(0), value.utf8.count <= 1023 else {
                throw MutyError("Enter a nonempty passphrase of at most 1023 UTF-8 bytes.")
            }
        }
        let handle = try Self.openKey(source)
        defer { try? handle.close() }
        original = try handle.readToEnd() ?? Data()
        guard !original.contains(0), let text = String(data: original, encoding: .utf8) else {
            throw MutyError("Invalid private key.")
        }
        // OpenSSH exposes public metadata without a second bcrypt derivation.
        let openSSH = text.hasPrefix("-----BEGIN OPENSSH")
        let before = try SSHKeyLibrary.details(text, secret: openSSH ? nil : current)
        guard before.protected == expected.protected, let fingerprint = before.fingerprint,
              expected.fingerprint == nil || expected.fingerprint == fingerprint else {
            throw MutyError("The key changed. Reopen SSH Keys.")
        }
        var key: ssh_key?
        defer { if let key { ssh_key_free(key) } }
        guard ssh_pki_import_privkey_base64(text, current ?? "", nil, nil, &key) == SSH_OK, let key else {
            throw MutyError("Cannot unlock this key. Check the current passphrase.")
        }
        let encoded: String
        if openSSH {
            encoded = try OpenSSHKeyContainer(text).rewrap(current: current, new: new)
        } else {
            let header = text.prefix { !$0.isNewline }
            let pkcs8 = header == "-----BEGIN PRIVATE KEY-----" || header == "-----BEGIN ENCRYPTED PRIVATE KEY-----"
            let expectedHeader = pkcs8 ? (new == nil ? "-----BEGIN PRIVATE KEY-----" : "-----BEGIN ENCRYPTED PRIVATE KEY-----") : String(header)
            guard let output = muty_rewrap_pem(text, current ?? "", new, pkcs8 ? 0 : 1) else {
                throw MutyError("Cannot write this key format. The original file is unchanged.")
            }
            defer { BIO_free(output) }
            let count = BIO_ctrl_pending(output)
            var data = Data(count: count)
            guard data.withUnsafeMutableBytes({ BIO_read(output, $0.baseAddress, Int32(count)) }) == count,
                  let pem = String(data: data, encoding: .utf8), pem.prefix(while: { !$0.isNewline }) == expectedHeader else {
                throw MutyError("Cannot preserve the private key format. The original file is unchanged.")
            }
            encoded = pem
        }
        let verified = try SSHKeyLibrary.details(encoded, secret: openSSH ? nil : new)
        var check: ssh_key?
        defer { if let check { ssh_key_free(check) } }
        guard verified.protected == (new != nil), verified.fingerprint == fingerprint,
              ssh_pki_import_privkey_base64(encoded, new ?? "", nil, nil, &check) == SSH_OK, let check,
              ssh_key_cmp(key, check, SSH_KEY_CMP_PRIVATE) == 0 else {
            throw MutyError("The rewritten private key failed verification.")
        }
        replacement = Data(encoded.utf8)
        details = verified
    }

    private static func openKey(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= 1_048_576,
              [mode_t(0o400), mode_t(0o600)].contains(info.st_mode & 0o7777) else {
            throw MutyError("Editing requires a regular key file owned by you with permissions 400 or 600 and no hard links.")
        }
        return handle
    }

    func commit(updateVault: () throws -> Void) throws {
        let file = try Self.openKey(source)
        defer { try? file.close() }
        guard flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0,
              try file.readToEnd() == original else { throw MutyError("The key changed or is in use.") }
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".muty-key-" + UUID().uuidString)
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var cleanup = true
        defer {
            try? output.close()
            if cleanup { unlink(temporary.path) }
        }
        var before = stat(), after = stat()
        guard fstat(file.fileDescriptor, &before) == 0,
              fcopyfile(file.fileDescriptor, fd, nil, copyfile_flags_t(COPYFILE_SECURITY)) == 0,
              fstat(fd, &after) == 0, before.st_mode == after.st_mode,
              before.st_uid == after.st_uid, before.st_gid == after.st_gid else {
            throw MutyError("Could not preserve key permissions.")
        }
        try output.write(contentsOf: replacement)
        try output.synchronize()
        try output.seek(toOffset: 0)
        guard try output.readToEnd() == replacement else { throw MutyError("Key write verification failed.") }
        func matches(_ handle: FileHandle, _ url: URL) -> Bool {
            var a = stat(), b = stat()
            return fstat(handle.fileDescriptor, &a) == 0 && lstat(url.path, &b) == 0 &&
                a.st_dev == b.st_dev && a.st_ino == b.st_ino && b.st_nlink == 1
        }
        // Keep the original inode available until the vault and catalog are committed.
        guard matches(file, source), matches(output, temporary),
              renamex_np(temporary.path, source.path, UInt32(RENAME_SWAP)) == 0 else {
            throw MutyError("Cannot atomically replace this key. Check folder permissions and filesystem support.")
        }
        do {
            try updateVault()
        } catch {
            guard matches(output, source), matches(file, temporary),
                  renamex_np(temporary.path, source.path, UInt32(RENAME_SWAP)) == 0 else {
                cleanup = false
                throw MutyError("Vault update and rollback failed. Original key retained at " + temporary.path)
            }
            throw error
        }
        cleanup = false
        guard matches(file, temporary), unlink(temporary.path) == 0 else {
            throw MutyError("Key updated. Could not delete the previous key at " + temporary.path)
        }
    }
}
