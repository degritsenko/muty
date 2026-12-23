import Foundation
import CryptoKit
import Security

struct BackupPassword: Codable {
    let sessionID: UUID
    let password: String
}

struct BackupKey: Codable, Identifiable {
    // Always allocate a local ID. An archive cannot choose a file name or vault slot.
    let id = UUID()
    let name: String
    let bytes: Data
    let fingerprint: String?
    var passphrase: String?
    var sessions: [UUID] = []
    enum CodingKeys: String, CodingKey { case name, bytes, fingerprint, passphrase, sessions }

    var record: SSHKeyRecord {
        SSHKeyRecord(id: id, name: name, path: "", imported: true,
                     fingerprint: fingerprint ?? "Fingerprint unavailable for encrypted PEM")
    }
}

struct FullBackup: Codable {
    var format = "muty.backup"
    var version = 3
    let configuration: ConfigurationBackup
    let passwords: [BackupPassword]
    var credentials: [SavedCredential]? = nil
    var privateKeys: [BackupKey]? = nil
    var bookmarks: [String: [SFTPBookmark]]? = nil
}

private struct EncryptedBackup: Codable {
    var format = "muty.backup.encrypted"
    var version = 1
    var kdf = "PBKDF2-HMAC-SHA256"
    var iterations = 600_000
    let salt: Data
    let ciphertext: Data
}

struct LockedBackup: Identifiable {
    let id = UUID()
    let data: Data
    var sourcePath: String? = nil
}

enum BackupArchive {
    private static let aad = Data("muty.backup.encrypted:1:PBKDF2-HMAC-SHA256:600000".utf8)

    static func encrypted(_ data: Data) throws -> Bool {
        struct Header: Decodable { let format: String }
        return try JSONDecoder().decode(Header.self, from: data).format == "muty.backup.encrypted"
    }

    static func encode(_ backup: FullBackup, masterPassword: String) throws -> Data {
        _ = try validatedConfiguration(from: backup, encrypted: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let plain = try encoder.encode(backup)
        guard plain.count <= ProtectedStorage.limit else { throw MutyError("Backup exceeds 64 MB.") }
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { throw MutyError("Could not generate backup salt.") }
        let sealed = try AES.GCM.seal(plain, using: ProtectedStorage.deriveKey(password: masterPassword, salt: salt), authenticating: aad)
        guard let combined = sealed.combined else { throw MutyError("Could not encrypt backup.") }
        let data = try encoder.encode(EncryptedBackup(salt: salt, ciphertext: combined))
        guard data.count <= ProtectedStorage.limit else { throw MutyError("Encrypted backup exceeds 64 MB.") }
        return data
    }

    static func decode(_ data: Data, masterPassword: String? = nil) throws -> ConfigurationBackup {
        guard data.count <= ProtectedStorage.limit else { throw MutyError("Backup exceeds 64 MB.") }
        let decoder = JSONDecoder()
        struct Header: Decodable { let format: String }
        switch try decoder.decode(Header.self, from: data).format {
        case "muty.sessions":
            let configuration = try decoder.decode(ConfigurationBackup.self, from: data).validated()
            guard configuration.sessions.allSatisfy({ $0.credentialID == nil }) else { throw MutyError("Configuration-only import cannot contain shared password references.") }
            return configuration
        case "muty.backup.encrypted":
            let envelope = try decoder.decode(EncryptedBackup.self, from: data)
            guard envelope.version == 1, envelope.kdf == "PBKDF2-HMAC-SHA256", envelope.iterations == 600_000,
                  envelope.salt.count == 16, let masterPassword else {
                throw MutyError("Unsupported encrypted backup or missing master password.")
            }
            let plain: Data
            do {
                plain = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.ciphertext),
                    using: ProtectedStorage.deriveKey(password: masterPassword, salt: envelope.salt), authenticating: aad)
            } catch { throw MutyError("Wrong master password or damaged backup.") }
            // Encrypted payload must be a full backup, never another envelope.
            guard try decoder.decode(Header.self, from: plain).format == "muty.backup" else {
                throw MutyError("Invalid encrypted backup payload.")
            }
            return try validatedConfiguration(from: decoder.decode(FullBackup.self, from: plain), encrypted: true)
        case "muty.backup": return try validatedConfiguration(from: decoder.decode(FullBackup.self, from: data), encrypted: false)
        default: throw MutyError("Invalid or unsupported muty backup.")
        }
    }

    private static func validatedConfiguration(from backup: FullBackup, encrypted: Bool) throws -> ConfigurationBackup {
        var configuration = try backup.configuration.validated()
        guard backup.format == "muty.backup", (1...3).contains(backup.version),
              backup.version == 3 || (backup.privateKeys == nil && backup.bookmarks == nil),
              backup.passwords.count <= configuration.sessions.count,
              Set(backup.passwords.map(\.sessionID)).count == backup.passwords.count else {
            throw MutyError("Invalid backup password records.")
        }
        let credentials = backup.credentials ?? []
        guard credentials.count <= 10000, Set(credentials.map(\.id)).count == credentials.count,
              Set(credentials.map { $0.title.lowercased() }).count == credentials.count else { throw MutyError("Invalid shared credentials in backup.") }
        for credential in credentials { _ = try credential.validated() }
        let credentialsByID = Dictionary(uniqueKeysWithValues: credentials.map { ($0.id, $0) })
        for session in configuration.sessions {
            if let id = session.credentialID {
                guard let credential = credentialsByID[id],
                      session.authentication.supportsPassword, session.connectionType.usesSSH,
                      session.user == credential.username else { throw MutyError("Missing or incompatible shared credential in backup.") }
            }
        }
        configuration.restoredCredentials = credentials
        let sessionsByID = Dictionary(uniqueKeysWithValues: configuration.sessions.map { ($0.id, $0) })
        let keys = backup.privateKeys ?? []
        guard keys.count <= 10000, encrypted || keys.isEmpty else {
            throw MutyError("Private keys require an encrypted backup.")
        }
        var bound = Set<UUID>()
        var fingerprints = Set<String>()
        for key in keys {
            guard !key.name.isEmpty, !key.name.contains("/"), !key.name.contains("\0"),
                  key.bytes.count <= 1_048_576, !key.bytes.contains(0),
                  let text = String(data: key.bytes, encoding: .utf8), text.hasPrefix("-----BEGIN "),
                  text.contains("PRIVATE KEY-----") else { throw MutyError("Invalid SSH key in backup.") }
            let details = try SSHKeyLibrary.details(text, secret: key.passphrase)
            guard details.fingerprint == key.fingerprint,
                  key.fingerprint.map({ fingerprints.insert($0).inserted }) ?? true,
                  key.passphrase == nil || details.protected else { throw MutyError("SSH key fingerprint or protection mismatch.") }
            if let secret = key.passphrase { try VaultStore.validatePassword(secret) }
            for id in key.sessions {
                guard let session = sessionsByID[id], session.connectionType.usesSSH,
                      session.authentication.supportsKey, session.keyFingerprint == key.fingerprint,
                      bound.insert(id).inserted else { throw MutyError("Invalid SSH key binding in backup.") }
            }
        }
        configuration.restoredKeys = keys
        configuration.restoredBookmarks = backup.bookmarks ?? [:]
        for entry in backup.passwords {
            guard let session = sessionsByID[entry.sessionID],
                  session.connectionType.usesSSH, session.authentication.supportsPassword, session.credentialID == nil,
                  !entry.password.isEmpty, entry.password.utf8.count <= 1023,
                  !entry.password.contains("\n"), !entry.password.contains("\r"), !entry.password.contains("\0") else {
                throw MutyError("Invalid backup password record.")
            }
            configuration.restoredPasswords[entry.sessionID] = entry.password
        }
        return configuration
    }
}
