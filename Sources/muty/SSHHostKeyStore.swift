import Foundation
import CryptoKit
import Darwin

// Preserve unsupported trust rules on disk and refuse connections that would
// otherwise bypass them.
enum SSHHostKeyStore {
    static func validate(file: URL) throws {
        try locked(file) { _, contents in _ = try records(contents) }
    }

    static func validateImport(_ contents: String) throws {
        do { _ = try records(contents) }
        catch { throw MutyError("Import cancelled. " + error.localizedDescription) }
    }

    private static func records(_ contents: String) throws -> [[Substring]] {
        var result: [[Substring]] = []
        for (index, line) in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            func invalid(_ reason: String) -> MutyError {
                MutyError("known_hosts line \(index + 1): " + reason)
            }
            guard !line.utf8.contains(0) else { throw invalid("Unexpected NUL byte.") }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first, !first.hasPrefix("#") else { continue }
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
            guard parts.count >= 3 else { throw invalid("Expected host, key type and public key.") }
            guard !parts[1].contains("-cert-") else { throw invalid("Host certificates are unsupported.") }
            guard Data(base64Encoded: String(parts[2])) != nil else { throw invalid("Invalid Base64 public key.") }
            result.append(parts)
        }
        return result
    }

    private static func locked<T>(_ file: URL, writing: Bool = false, action: (FileHandle, String) throws -> T) throws -> T {
        let mode = writing ? (O_RDWR | O_APPEND) : O_RDONLY
        let fd = open(file.path, mode | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MutyError("Cannot open known_hosts.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= 16_000_000,
              flock(fd, (writing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0,
              let contents = String(data: try handle.readToEnd() ?? Data(), encoding: .utf8) else { throw MutyError("Invalid or busy known_hosts.") }
        return try action(handle, contents)
    }

    static func verify(file: URL, profile: SessionProfile, entry: String,
                       confirm: (String) throws -> Bool) throws {
        let host = profile.host.lowercased()
        let endpoint = profile.port == 22 ? host : "[\(host)]:\(profile.port)"
        let key = entry.split(whereSeparator: \.isWhitespace)
        guard key.count == 3, key[0].lowercased() == endpoint, !key[1].contains("-cert-"),
              let bytes = Data(base64Encoded: String(key[2])) else { throw MutyError("Unsupported host key.") }
        func check(approved: Bool) throws -> Bool {
            try locked(file, writing: approved) { handle, contents in
                let entries = try records(contents)
                let matches = entries.filter { fields in
                    fields[0].split(separator: ",").contains { $0.lowercased() == endpoint }
                }
                if matches.contains(where: { $0[1] == key[1] && $0[2] == key[2] }) { return true }
                guard matches.isEmpty else { throw MutyError("SSH host key changed for " + endpoint) }
                if !approved { return false }
                let prefix = contents.isEmpty || contents.hasSuffix("\n") ? "" : "\n"
                try handle.write(contentsOf: Data((prefix + key.joined(separator: " ") + "\n").utf8))
                try handle.synchronize()
                return true
            }
        }
        if try check(approved: false) { return }
        let digest = Data(SHA256.hash(data: bytes)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        guard try confirm("\(endpoint)\n\(key[1]) SHA256:\(digest)") else { throw CancellationError() }
        _ = try check(approved: true)
    }
}
