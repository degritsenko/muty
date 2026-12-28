import Foundation
import CryptoKit
import Darwin

struct KnownHostEntry: Identifiable {
    let id: Int
    let hosts: String
    let keyType: String
    let line: Substring
    let encodedKey: Substring
    let bytes: Data
    var fingerprint: String { SSHHostKeyStore.fingerprint(bytes) }
    let marker: String?
    var algorithm: String {
        switch keyType {
        case "ssh-ed25519": return "ED25519"
        case "ssh-rsa": return "RSA"
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521": return "ECDSA"
        default: return keyType
        }
    }
    var displayHost: String { hosts.hasPrefix("|1|") ? "Hashed host" : hosts }
    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty || (hosts + " " + keyType + " " + fingerprint).localizedCaseInsensitiveContains(query) { return true }
        let parts = hosts.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[1] == "1", let salt = Data(base64Encoded: String(parts[2])),
              let expected = Data(base64Encoded: String(parts[3])) else { return false }
        return [query, query.lowercased()].contains { value in
            Data(HMAC<Insecure.SHA1>.authenticationCode(for: Data(value.utf8), using: SymmetricKey(data: salt))) == expected
        }
    }
}

enum SSHHostKeyStore {
    private static let limit = 16_000_000

    static func prepare(file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let fd = open(file.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), fchmod(fd, 0o600) == 0 else {
            throw MutyError("Host-key file must be a regular file owned by the current user.")
        }
    }

    static func fingerprint(_ bytes: Data) -> String {
        "SHA256:" + Data(SHA256.hash(data: bytes)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    static func validate(file: URL) throws {
        try locked(file) { _, contents in _ = try records(contents) }
    }

    // Only Settings may display unsupported trust rules for inspection and removal.
    private static func records(_ contents: String, forDisplay: Bool = false) throws -> [KnownHostEntry] {
        var result: [KnownHostEntry] = []
        for (index, line) in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            func invalid(_ reason: String) -> MutyError {
                MutyError("known_hosts line \(index + 1): " + reason)
            }
            if !forDisplay && line.utf8.contains(0) { throw invalid("Unexpected NUL byte.") }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first, !first.hasPrefix("#") else { continue }
            if !forDisplay {
                switch first {
                case "@revoked": throw invalid("Revoked keys are unsupported.")
                case "@cert-authority": throw invalid("Certificate authorities are unsupported.")
                default: break
                }
                if first.contains("@") { throw invalid("Unsupported host marker.") }
                if first.contains("|") { throw invalid("Hashed host names are unsupported.") }
                if first.contains(where: { "!*?".contains($0) }) { throw invalid("Host patterns are unsupported.") }
                if first.contains(where: { "\\#".contains($0) }) { throw invalid("Invalid host name.") }
                guard first.split(separator: ",", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }) else {
                    throw invalid("Empty host name in list.")
                }
            }
            let offset = first.hasPrefix("@") ? 1 : 0
            guard parts.count >= offset + 3 else {
                if forDisplay { continue }
                throw invalid("Expected host, key type and public key.")
            }
            let type = parts[offset + 1], key = parts[offset + 2]
            if !forDisplay && type.contains("-cert-") { throw invalid("Host certificates are unsupported.") }
            guard let bytes = Data(base64Encoded: String(key)), !bytes.isEmpty else {
                if forDisplay { continue }
                throw invalid("Invalid Base64 public key.")
            }
            result.append(KnownHostEntry(id: index, hosts: String(parts[offset]), keyType: String(type),
                                         line: line, encodedKey: key, bytes: bytes, marker: offset == 1 ? String(first) : nil))
        }
        return result
    }

    private enum Access { case read, source, append, edit }

    private static func locked<T>(_ file: URL, _ access: Access = .read, action: (FileHandle, String) throws -> T) throws -> T {
        let writing = access == .append || access == .edit
        let mode = writing ? O_RDWR | (access == .append ? O_APPEND : 0) : O_RDONLY
        let fd = open(file.path, mode | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MutyError("Cannot open known_hosts.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              access == .source || info.st_uid == getuid(),
              flock(fd, (writing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else { throw MutyError("Invalid or busy known_hosts.") }
        guard info.st_size <= limit else { throw MutyError("Host-key file exceeds 16 MB.") }
        let data = try handle.readToEnd() ?? Data()
        guard data.count <= limit, let contents = String(data: data, encoding: .utf8) else { throw MutyError("Invalid host-key file.") }
        return try action(handle, contents)
    }

    private static func append(_ lines: String, to handle: FileHandle, contents: String) throws {
        let prefix = contents.isEmpty || contents.hasSuffix("\n") ? "" : "\n"
        let data = Data((prefix + lines + "\n").utf8)
        guard contents.utf8.count + data.count <= limit else { throw MutyError("Host-key file exceeds 16 MB.") }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    static func load(_ file: URL) throws -> (String, [KnownHostEntry]) {
        try locked(file) { _, text in (text, try records(text, forDisplay: true)) }
    }

    static func importKeys(from source: URL, to file: URL) throws -> Int {
        let source = source.resolvingSymlinksInPath()
        guard source != file.resolvingSymlinksInPath() else { throw MutyError("Choose a different source host-key file.") }
        guard FileManager.default.fileExists(atPath: source.path) else { throw MutyError("OpenSSH known_hosts was not found.") }
        let imported = try locked(source, .source) { _, text in
            do { return try records(text) }
            catch { throw MutyError("Import cancelled. " + error.localizedDescription) }
        }
        guard !imported.isEmpty else { throw MutyError("No host keys were found in the source file.") }
        try prepare(file: file)
        return try locked(file, .append) { handle, text in
            var existing = Set(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            let additions = imported.map { $0.line.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { existing.insert($0).inserted }
            if !additions.isEmpty { try append(additions.joined(separator: "\n"), to: handle, contents: text) }
            return additions.count
        }
    }

    static func remove(_ entries: [KnownHostEntry], from file: URL, snapshot: String) throws {
        try locked(file, .edit) { handle, current in
            let fd = handle.fileDescriptor
            var original = stat()
            guard fstat(fd, &original) == 0, current.utf8.starts(with: snapshot.utf8) else {
                throw MutyError("Host-key file changed. Refresh before deleting.")
            }
            func unchangedFile() -> Bool {
                var info = stat()
                return lstat(file.path, &info) == 0 && info.st_ino == original.st_ino &&
                    info.st_dev == original.st_dev && info.st_size >= snapshot.utf8.count
            }
            var expected = Data(snapshot.utf8)
            // Comment in place so concurrent appends survive.
            for entry in entries {
                guard unchangedFile() else { throw MutyError("Host-key file changed. Refresh before deleting.") }
                let offset = snapshot.utf8.distance(from: snapshot.startIndex, to: entry.line.startIndex)
                var comment: UInt8 = 35
                guard pwrite(fd, &comment, 1, off_t(offset)) == 1 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                expected[offset] = comment
            }
            try handle.synchronize()
            try handle.seek(toOffset: 0)
            guard unchangedFile(), try handle.read(upToCount: expected.count) == expected else {
                throw MutyError("Host-key file changed during removal. Refresh the list.")
            }
        }
    }

    static func verify(file: URL, profile: SessionProfile, entry: String,
                       confirm: (String) throws -> Bool) throws {
        let host = profile.host.lowercased()
        let endpoint = profile.port == 22 ? host : "[\(host)]:\(profile.port)"
        let key = entry.split(whereSeparator: \.isWhitespace)
        guard key.count == 3, key[0].lowercased() == endpoint, !key[1].contains("-cert-"),
              let bytes = Data(base64Encoded: String(key[2])) else { throw MutyError("Unsupported host key.") }
        func check(approved: Bool) throws -> Bool {
            try locked(file, approved ? .append : .read) { handle, contents in
                let entries = try records(contents)
                let matches = entries.filter { record in
                    record.hosts.split(separator: ",").contains { $0.lowercased() == endpoint }
                }
                if matches.contains(where: { $0.keyType == key[1] && $0.encodedKey == key[2] }) { return true }
                guard matches.isEmpty else { throw MutyError("SSH host key changed for " + endpoint) }
                if !approved { return false }
                try append(key.joined(separator: " "), to: handle, contents: contents)
                return true
            }
        }
        if try check(approved: false) { return }
        guard try confirm("\(endpoint)\n\(key[1]) \(fingerprint(bytes))") else { throw CancellationError() }
        _ = try check(approved: true)
    }
}
