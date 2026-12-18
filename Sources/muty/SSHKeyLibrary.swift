import Observation
import Foundation
import AppKit
import Darwin
import CLibSSH

struct SSHKeyRecord: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var path: String
    var imported: Bool
    var fingerprint: String
    var passphraseID: UUID?
    var pendingDeletion: Bool?
}

@MainActor
@Observable
final class SSHKeyLibrary {
    private(set) var keys: [SSHKeyRecord] = []
    private(set) var busy = false
    private(set) var loadError: String?
    let directory: URL
    private var catalog: URL { directory.appendingPathComponent("keys.json") }

    private let vault: VaultStore

    init(directory: URL, vault: VaultStore) {
        self.vault = vault
        self.directory = directory
        do {
            if FileManager.default.fileExists(atPath: catalog.path) {
                keys = try JSONDecoder().decode([SSHKeyRecord].self, from: Data(contentsOf: catalog))
                guard Set(keys.map(\.id)).count == keys.count else { throw MutyError("Duplicate SSH key IDs.") }
            }
        } catch { loadError = "Cannot read key library. No changes will be saved. \(error.localizedDescription)" }
    }

    func path(for id: UUID) throws -> String {
        guard let key = keys.first(where: { $0.id == id }) else { throw MutyError("SSH key was removed. Select another key in Session Settings.") }
        guard key.pendingDeletion != true else { throw MutyError("Key deletion is pending. Retry Remove in Settings.") }
        let path = key.imported ? directory.appendingPathComponent(key.id.uuidString).path : key.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: path) else { throw MutyError("SSH key file is unavailable. Download cloud files locally or select another file.") }
        try Self.validateConnectionKey(URL(fileURLWithPath: path))
        return path
    }

    nonisolated static func validateConnectionKey(_ file: URL) throws {
        let path = file.resolvingSymlinksInPath().path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              FileManager.default.isReadableFile(atPath: path) else {
            throw MutyError("Choose a readable private-key file.")
        }
        guard let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else {
            let permissions = (attributes[.posixPermissions] as? NSNumber).map { String(format: "%04o", $0.intValue) } ?? "unknown"
            throw MutyError("SSH private-key permissions are too open (" + permissions + "): " + path
                            + "\nRun in Terminal:\nchmod 600 " + SSHNetworking.quote(path))
        }
    }

    @discardableResult
    func add(file: URL, copy: Bool) throws -> SSHKeyRecord {
        guard loadError == nil else { throw MutyError(loadError!) }
        guard !busy else { throw MutyError("Key import is in progress.") }
        return try register(Self.prepareKey(file: file, copy: copy, directory: directory))
    }

    func addAsync(file: URL, copy: Bool) async throws -> SSHKeyRecord {
        guard loadError == nil else { throw MutyError(loadError!) }
        guard !busy else { throw MutyError("Key import is in progress.") }
        busy = true
        defer { busy = false }
        let directory = self.directory
        var key = try await Task.detached(priority: .userInitiated) {
            try Self.prepareKey(file: file, copy: copy, directory: directory)
        }.value
        let prepared = key
        var registered = false
        defer {
            if !registered, prepared.imported {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(prepared.id.uuidString))
            }
        }
        try Task.checkCancellation()
        var passphrase = try await verifyKey(prepared)
        defer { passphrase = nil }
        if let passphrase {
            try vault.ensureAvailable()
            let secretID = UUID()
            try vault.write(id: secretID, password: passphrase)
            key.passphraseID = secretID
        }
        do {
            let result = try register(key)
            registered = true
            return result
        } catch {
            if let secretID = key.passphraseID { try vault.delete(id: secretID) }
            throw error
        }
    }

    private func verifyKey(_ key: SSHKeyRecord) async throws -> String? {
        let file = key.imported ? directory.appendingPathComponent(key.id.uuidString) : URL(fileURLWithPath: key.path)

        func canUnlock(with passphrase: String) async throws -> Bool {
            let result = await Task.detached(priority: .userInitiated) {
                Self.canImportPrivateKey(file, passphrase: passphrase)
            }.value
            try Task.checkCancellation()
            return result
        }

        if try await canUnlock(with: "") { return nil }

        for attempt in 0..<3 {
            try Task.checkCancellation()
            let panel = NativeSSHPasswordPanel(endpoint: key.name,
                                              prompt: attempt == 0 ? "Passphrase:" : "Passphrase rejected. Try again:",
                                              canSave: true, replaceSaved: false, passphrase: true)
            let result = panel.run() == .OK ? panel.result : nil
            panel.clearSecrets()
            guard let (secret, remember) = result else { throw CancellationError() }
            try Task.checkCancellation()
            if try await canUnlock(with: secret) { return remember ? secret : nil }
        }
        throw MutyError("Cannot unlock the SSH key. Check its passphrase and add it again.")
    }

    nonisolated static func canImportPrivateKey(_ file: URL, passphrase: String) -> Bool {
        guard !passphrase.utf8.contains(0) else { return false }
        var key: ssh_key?
        defer { if let key { ssh_key_free(key) } }
        return ssh_pki_import_privkey_file(file.path, passphrase, nil, nil, &key) == SSH_OK && key != nil
    }

    private func register(_ key: SSHKeyRecord) throws -> SSHKeyRecord {
        do { try save(keys + [key]) }
        catch {
            if key.imported { try? FileManager.default.removeItem(at: directory.appendingPathComponent(key.id.uuidString)) }
            throw error
        }
        return key
    }

    nonisolated private static func prepareKey(file: URL, copy: Bool, directory: URL) throws -> SSHKeyRecord {
        if !copy { try validateConnectionKey(file) }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = attributes[.size] as? NSNumber, size.intValue <= 1_048_576,
              attributes[.type] as? FileAttributeType == .typeRegular else {
            throw MutyError("Select a regular private-key file smaller than 1 MB.")
        }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count <= 1_048_576, let text = String(data: data, encoding: .utf8),
              text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") ||
              text.hasPrefix("-----BEGIN RSA PRIVATE KEY-----") ||
              text.hasPrefix("-----BEGIN EC PRIVATE KEY-----") ||
              text.hasPrefix("-----BEGIN DSA PRIVATE KEY-----") ||
              text.hasPrefix("-----BEGIN PRIVATE KEY-----") ||
              text.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----") else {
            throw MutyError("Select an OpenSSH/PEM private key, not a .pub or PuTTY .ppk file. Convert .ppk with PuTTYgen first.")
        }
        let fingerprint: String
        do { fingerprint = try Self.fingerprint(text) }
        catch {
            let encryptedPEM = text.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----") ||
                (text.contains("Proc-Type: 4,ENCRYPTED") && text.contains("DEK-Info:"))
            guard encryptedPEM else { throw error }
            fingerprint = "Fingerprint unavailable for encrypted PEM (validated by SSH on connect)"
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let key = SSHKeyRecord(id: UUID(), name: file.lastPathComponent, path: copy ? "" : file.path,
                               imported: copy, fingerprint: fingerprint)
        let destination = directory.appendingPathComponent(key.id.uuidString)
        if copy {
            // Copy unchanged bytes, retaining the original key's passphrase protection.
            try data.write(to: destination, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
        return key
    }

    func savePassphrase(_ secret: String, for id: UUID) throws {
        guard !busy, let index = keys.firstIndex(where: { $0.id == id && $0.pendingDeletion != true }) else {
            throw MutyError("SSH key is unavailable or the key library is busy.")
        }
        try vault.ensureAvailable()
        let secretID = keys[index].passphraseID ?? UUID()
        try vault.write(id: secretID, password: secret)
        if keys[index].passphraseID == nil {
            var updated = keys
            updated[index].passphraseID = secretID
            do { try save(updated) }
            catch {
                try vault.delete(id: secretID)
                throw error
            }
        }
    }

    func rename(_ key: SSHKeyRecord, to name: String) throws {
        guard !busy else { throw MutyError("Key import is in progress.") }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw MutyError("Enter a key name.") }
        var updated = keys
        guard let index = updated.firstIndex(where: { $0.id == key.id }) else { return }
        updated[index].name = value
        try save(updated)
    }

    func remove(_ key: SSHKeyRecord) throws {
        guard !busy else { throw MutyError("Key import is in progress.") }
        guard let current = keys.first(where: { $0.id == key.id }) else { return }
        if current.passphraseID != nil { try vault.ensureAvailable() }
        // Keep a retryable record until file and secret cleanup both finish.
        var pending = keys
        if let index = pending.firstIndex(where: { $0.id == current.id }) {
            pending[index].pendingDeletion = true
        }
        try save(pending)
        if current.imported {
            let file = directory.appendingPathComponent(current.id.uuidString)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        if let secretID = current.passphraseID {
            try vault.delete(id: secretID)
        }
        try save(keys.filter { $0.id != current.id })
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func save(_ updated: [SSHKeyRecord]) throws {
        guard loadError == nil else { throw MutyError(loadError!) }
        try prepareDirectory()
        try JSONEncoder().encode(updated).write(to: catalog, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: catalog.path)
        keys = updated
    }

    nonisolated private static func fingerprint(_ text: String) throws -> String {
        var key: ssh_key?
        defer { if let key { ssh_key_free(key) } }
        if text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") {
            key = try openSSHPublicKey(text)
        } else {
            guard ssh_pki_import_privkey_base64(text, "", nil, nil, &key) == SSH_OK, key != nil else {
                throw MutyError("Cannot inspect this private key.")
            }
        }

        var hash: UnsafeMutablePointer<UInt8>?
        var length = 0
        defer { ssh_clean_pubkey_hash(&hash) }
        guard ssh_get_publickey_hash(key, SSH_PUBLICKEY_HASH_SHA256, &hash, &length) == SSH_OK,
              let hash, let fingerprint = ssh_get_fingerprint_hash(SSH_PUBLICKEY_HASH_SHA256, hash, length) else {
            throw MutyError("Cannot read key fingerprint.")
        }
        defer { ssh_string_free_char(fingerprint) }
        return String(cString: fingerprint)
    }

    // The OpenSSH container stores its public key outside the encrypted section.
    nonisolated private static func openSSHPublicKey(_ text: String) throws -> ssh_key {
        let invalid = MutyError("Cannot inspect this OpenSSH private key.")
        let lines = text.split(whereSeparator: \.isNewline)
        let magic = Data("openssh-key-v1\0".utf8)
        guard lines.last == "-----END OPENSSH PRIVATE KEY-----",
              let container = Data(base64Encoded: lines.dropFirst().dropLast().joined()),
              container.starts(with: magic) else { throw invalid }

        func readUInt32(_ bytes: inout Data.SubSequence) throws -> Int {
            guard bytes.count >= 4 else { throw invalid }
            let value = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            bytes = bytes.dropFirst(4)
            return value
        }

        func readField(_ bytes: inout Data.SubSequence) throws -> Data.SubSequence {
            let length = try readUInt32(&bytes)
            guard bytes.count >= length else { throw invalid }
            let field = bytes.prefix(length)
            bytes = bytes.dropFirst(length)
            return field
        }

        var fields = container.dropFirst(magic.count)
        for _ in 0..<3 { _ = try readField(&fields) } // cipher name, KDF name, KDF options
        guard try readUInt32(&fields) == 1 else { throw invalid }
        let publicBlob = try readField(&fields)
        let privateBlob = try readField(&fields)
        guard !privateBlob.isEmpty, fields.isEmpty else { throw invalid }

        var publicFields = publicBlob
        let algorithm = try readField(&publicFields)
        guard !algorithm.contains(0), let name = String(data: algorithm, encoding: .utf8) else { throw invalid }
        var key: ssh_key?
        let status = ssh_pki_import_pubkey_base64(publicBlob.base64EncodedString(), ssh_key_type_from_name(name), &key)
        guard status == SSH_OK, let key else {
            if let key { ssh_key_free(key) }
            throw invalid
        }
        return key
    }
}
