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

    func fileURL(for key: SSHKeyRecord) -> URL {
        key.imported ? directory.appendingPathComponent(key.id.uuidString) : URL(fileURLWithPath: key.path)
    }

    func expectedFingerprint(for id: UUID?) -> String? {
        guard let id, let key = keys.first(where: { $0.id == id }),
              key.fingerprint.hasPrefix("SHA256:") else { return nil }
        return key.fingerprint
    }

    func verifyExternalBinding(_ id: UUID) throws {
        let file = URL(fileURLWithPath: try path(for: id))
        guard let expected = expectedFingerprint(for: id) else {
            throw MutyError("Cannot verify this external SSH key. Import a managed copy or select another key.")
        }
        var fingerprint = try Self.inspect(file).fingerprint
        if fingerprint == nil, let slot = keys.first(where: { $0.id == id })?.passphraseID,
           let secret = try vault.read(id: slot) {
            fingerprint = try Self.inspect(file, secret: secret).fingerprint
        }
        guard fingerprint == expected else {
            throw MutyError("External SSH key changed or cannot be verified: " + file.lastPathComponent)
        }
    }

    func path(for id: UUID) throws -> String {
        guard let key = keys.first(where: { $0.id == id }) else { throw MutyError("SSH key was removed. Select another key in Session Settings.") }
        guard key.pendingDeletion != true else { throw MutyError("Key deletion is pending. Retry Remove in Settings.") }
        let path = fileURL(for: key).path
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
        let file = fileURL(for: key)

        func canUnlock(with passphrase: String) async throws -> Bool {
            let result = await Task.detached(priority: .userInitiated) {
                Self.canImportPrivateKey(file, passphrase: passphrase)
            }.value
            try Task.checkCancellation()
            return result
        }

        if try await canUnlock(with: "") { return nil }

        try Task.checkCancellation()
        let panel = NativeSSHPasswordPanel(endpoint: key.name, prompt: "Passphrase:",
                                          canSave: true, replaceSaved: false, passphrase: true)
        panel.validationFile = file
        defer { panel.clearSecrets() }
        guard panel.run() == .OK, let (secret, remember) = panel.result else { throw CancellationError() }
        try Task.checkCancellation()
        return remember ? secret : nil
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
        let fingerprint = try Self.details(text).fingerprint ?? "Fingerprint unavailable for encrypted PEM"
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
        guard !busy else { throw MutyError("Key library is busy.") }
        busy = true
        defer { busy = false }
        try storeVerifiedPassphrase(secret, for: id)
    }

    private func storeVerifiedPassphrase(_ secret: String, for id: UUID) throws {
        guard let index = keys.firstIndex(where: { $0.id == id && $0.pendingDeletion != true }) else {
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

    func unlockDetails(for record: SSHKeyRecord, saveSecret: Bool) async throws -> Details {
        guard !busy else { throw MutyError("Key library is busy.") }
        let file = URL(fileURLWithPath: try path(for: record.id))
        busy = true
        defer { busy = false }
        var saved: String?
        if !saveSecret, let id = record.passphraseID {
            try vault.ensureAvailable()
            saved = try vault.read(id: id)
        }
        let rejected: Bool
        if let value = saved {
            rejected = await Task.detached(priority: .userInitiated) {
                !Self.canImportPrivateKey(file, passphrase: value)
            }.value
            try Task.checkCancellation()
        } else { rejected = false }
        let secret: String
        if let saved, !rejected { secret = saved }
        else {
            let panel = NativeSSHPasswordPanel(endpoint: record.name,
                prompt: rejected ? "Saved passphrase rejected. Try again:" : saveSecret ? "Passphrase to verify and save in vault:" : "Passphrase:",
                canSave: false, replaceSaved: false, passphrase: true)
            panel.validationFile = file
            defer { panel.clearSecrets() }
            guard panel.run() == .OK, let value = panel.result?.0 else { throw CancellationError() }
            secret = value
        }
        let info = try await Task.detached(priority: .userInitiated) {
            try Self.inspect(file, secret: secret)
        }.value
        try Task.checkCancellation()
        guard info.protected else { throw MutyError("This key has no passphrase.") }
        if saveSecret { try storeVerifiedPassphrase(secret, for: record.id) }
        return info
    }

    func changeProtection(of record: SSHKeyRecord, expected: Details, current: String?, new: String?) async throws -> Details {
        guard !busy, keys.contains(record), record.pendingDeletion != true else { throw MutyError("Key unavailable.") }
        busy = true
        defer { busy = false }
        let url = fileURL(for: record)
        let replacement = try await Task.detached(priority: .userInitiated) {
            try SSHKeyReplacement(source: url, expected: expected, current: current, new: new)
        }.value
        try Task.checkCancellation()
        let path = url.resolvingSymlinksInPath()
        let affected = keys.indices.filter { fileURL(for: keys[$0]).resolvingSymlinksInPath() == path }
        let ids = affected.compactMap { keys[$0].passphraseID }
        var updated = keys
        for index in affected {
            if new == nil { updated[index].passphraseID = nil }
            if let fingerprint = replacement.details.fingerprint { updated[index].fingerprint = fingerprint }
        }
        if !ids.isEmpty { try vault.ensureAvailable() }
        try Task.checkCancellation()
        try replacement.commit {
            let previous = ids.isEmpty ? nil : try vault.snapshot()
            if var document = previous {
                for id in ids { document.sessionPasswords[id.uuidString] = new }
                try vault.replace(document)
            }
            do { if updated != keys { try save(updated) } }
            catch {
                if let previous { try vault.replace(previous) }
                throw error
            }
        }
        return replacement.details
    }

    func forgetPassphrase(for id: UUID) throws {
        guard !busy, let index = keys.firstIndex(where: { $0.id == id }),
              let secretID = keys[index].passphraseID else { return }
        busy = true
        defer { busy = false }
        try vault.ensureAvailable()
        let previous = try vault.read(id: secretID)
        var updated = keys
        updated[index].passphraseID = nil
        try vault.delete(id: secretID)
        do { try save(updated) }
        catch {
            if let previous { try vault.write(id: secretID, password: previous) }
            throw error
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

    struct Details: Sendable {
        let type: String
        let protected: Bool
        let fingerprint: String?
        let publicKey: String?
    }

    nonisolated static func inspect(_ file: URL, secret: String? = nil) throws -> Details {
        try validateConnectionKey(file)
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= 1_048_576 else { throw MutyError("SSH key is too large.") }
        let text = try String(contentsOf: file, encoding: .utf8)
        return try details(text, secret: secret)
    }

    nonisolated static func details(_ text: String, secret: String? = nil) throws -> Details {
        var key: ssh_key?
        defer { if let key { ssh_key_free(key) } }
        let protected: Bool
        let openSSH = text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----")
        if openSSH && secret == nil {
            (key, protected) = try openSSHPublicKey(text)
        } else {
            if let secret, secret.isEmpty || secret.utf8.contains(0) { throw MutyError("Invalid passphrase.") }
            if openSSH {
                let (publicPart, encrypted) = try openSSHPublicKey(text)
                ssh_key_free(publicPart)
                protected = encrypted
            } else {
                protected = text.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----") ||
                    (text.contains("Proc-Type: 4,ENCRYPTED") && text.contains("DEK-Info:"))
            }
            if protected && secret == nil {
                return Details(type: "PEM", protected: true, fingerprint: nil, publicKey: nil)
            }
            guard ssh_pki_import_privkey_base64(text, secret ?? "", nil, nil, &key) == SSH_OK, key != nil else {
                throw MutyError(secret == nil ? "Cannot inspect this private key." : "Cannot unlock this key. Check the passphrase.")
            }
        }
        var encoded: UnsafeMutablePointer<CChar>?
        defer { if let encoded { ssh_string_free_char(encoded) } }
        guard let key, ssh_pki_export_pubkey_base64(key, &encoded) == SSH_OK, let encoded,
              let blob = Data(base64Encoded: String(cString: encoded)) else {
            throw MutyError("Cannot export the public key.")
        }
        var fields = blob[...]
        let algorithm = String(decoding: try readField(&fields), as: UTF8.self)
        var type = algorithm.replacingOccurrences(of: "ssh-", with: "").uppercased()
        if algorithm == "ssh-rsa" {
            _ = try readField(&fields) // exponent
            let modulus = try readField(&fields).drop(while: { $0 == 0 })
            if let first = modulus.first { type = "RSA \(modulus.count * 8 - first.leadingZeroBitCount)" }
        } else if algorithm.hasPrefix("ecdsa-sha2-nistp") {
            type = "ECDSA " + algorithm.suffix(3)
        }
        return Details(type: type, protected: protected, fingerprint: try keyFingerprint(key),
                       publicKey: algorithm + " " + String(cString: encoded))
    }

    nonisolated static func keyFingerprint(_ key: ssh_key) throws -> String {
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

    nonisolated static func readField(_ bytes: inout Data.SubSequence) throws -> Data.SubSequence {
        let length = try readUInt32(&bytes)
        guard bytes.count >= length else { throw MutyError("Invalid SSH key field.") }
        defer { bytes = bytes.dropFirst(length) }
        return bytes.prefix(length)
    }

    nonisolated static func readUInt32(_ bytes: inout Data.SubSequence) throws -> Int {
        guard bytes.count >= 4 else { throw MutyError("Invalid SSH key length.") }
        defer { bytes = bytes.dropFirst(4) }
        return bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    }

    // The OpenSSH container stores its public key outside the encrypted section.
    nonisolated private static func openSSHPublicKey(_ text: String) throws -> (ssh_key, Bool) {
        let invalid = MutyError("Cannot inspect this OpenSSH private key.")
        let container = try OpenSSHKeyContainer(text)
        let publicBlob = container.publicBlob
        var publicFields = publicBlob
        let algorithm = try readField(&publicFields)
        guard !algorithm.contains(0), let name = String(data: algorithm, encoding: .utf8) else { throw invalid }
        var key: ssh_key?
        let status = ssh_pki_import_pubkey_base64(publicBlob.base64EncodedString(), ssh_key_type_from_name(name), &key)
        guard status == SSH_OK, let key else {
            if let key { ssh_key_free(key) }
            throw invalid
        }
        return (key, container.protected)
    }
}

extension SSHKeyLibrary {
    func backupKeys(profiles: [SessionProfile], configuration: inout ConfigurationBackup,
                    includePasswords: Bool) throws -> [BackupKey] {
        guard !busy, loadError == nil else { throw MutyError("SSH key library unavailable.") }
        var result: [BackupKey] = []
        var indices: [UUID: Int] = [:]
        var paths: [URL: Int] = [:]
        func capture(_ url: URL, name: String, record: SSHKeyRecord? = nil) throws -> Int {
            try Self.validateConnectionKey(url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 1_048_577), data.count <= 1_048_576,
                  let text = String(data: data, encoding: .utf8) else { throw MutyError("Invalid or oversized key: " + name) }
            var secret: String?
            if includePasswords, let id = record?.passphraseID {
                guard let value = try vault.read(id: id) else { throw MutyError("Missing passphrase for " + name) }
                secret = value
            }
            let fingerprint = try Self.details(text, secret: secret).fingerprint
            if let expected = record?.fingerprint, expected.hasPrefix("SHA256:"), expected != fingerprint {
                throw MutyError("SSH key changed: " + name)
            }
            if let index = result.firstIndex(where: { $0.bytes == data || (fingerprint != nil && $0.fingerprint == fingerprint) }) {
                if secret != nil && result[index].bytes == data { result[index].passphrase = secret }
                return index
            }
            result.append(BackupKey(name: name, bytes: data, fingerprint: fingerprint, passphrase: secret))
            return result.count - 1
        }
        for key in keys where key.pendingDeletion != true {
            let url = fileURL(for: key)
            let index = try capture(url, name: key.name, record: key)
            indices[key.id] = index
            paths[url] = index
        }
        for (i, profile) in profiles.enumerated() where profile.connectionType.usesSSH && profile.authentication.supportsKey {
            let index: Int
            if let id = profile.keyID, let found = indices[id] {
                index = found
            } else if profile.keyID == nil, let path = profile.identityFile, !path.isEmpty {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                index = try paths[url] ?? capture(url, name: url.lastPathComponent)
                paths[url] = index
            } else { throw MutyError("Missing SSH key for " + profile.name) }
            result[index].sessions.append(profile.id)
            configuration.sessions[i].keyName = result[index].name
            configuration.sessions[i].keyFingerprint = result[index].fingerprint
        }
        return result
    }

    func install(_ additions: [BackupKey], records: [SSHKeyRecord], commit: () throws -> Void) throws {
        guard !additions.isEmpty else { return try commit() }
        guard !busy, loadError == nil else { throw MutyError("SSH key library unavailable.") }
        try prepareDirectory()
        let original = keys
        var written: [URL] = []
        do {
            for key in additions {
                let url = fileURL(for: key.record)
                try key.bytes.write(to: url, options: .withoutOverwriting)
                written.append(url)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            try save(original + records)
            try commit()
        } catch {
            var failed = false
            do { try save(original) } catch { failed = true }
            for url in written {
                do { try FileManager.default.removeItem(at: url) } catch { failed = true }
            }
            if failed { throw MutyError("SSH key rollback incomplete. Check the key library before retrying.") }
            throw error
        }
    }
}
