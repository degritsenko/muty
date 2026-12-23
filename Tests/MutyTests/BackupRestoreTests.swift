import Foundation
@testable import muty

@MainActor
enum BackupRestoreTests {
    static func credentialIdentityConflicts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty-restore-identity-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: ProfileStore(directory: directory))
        try model.vault.initialize(masterPassword: nil)
        let original = SavedCredential(title: "Archive", username: "tester", password: "original-fixture")
        let other = SavedCredential(title: "Prod", username: "tester", password: "other-fixture")
        try model.vault.saveCredential(other)
        try model.vault.saveCredential(original)
        let before = try model.vault.snapshot()
        let beforeBytes = try Data(contentsOf: model.vault.file)
        let incoming = SavedCredential(id: original.id, title: "Prod", username: "tester", password: "backup-fixture")
        var backup = try BackupArchive.decode(BackupArchive.encode(
            FullBackup(configuration: ConfigurationBackup(sessions: [], folders: []),
                       passwords: [], credentials: [incoming]), masterPassword: "fixture"), masterPassword: "fixture")
        for replace in [false, true] {
            do {
                _ = try model.prepareRestore(backup, selected: [], keyBindings: [:],
                                             options: .init(restorePasswords: true, replacePasswords: replace))
                preconditionFailure("Conflicting UUID and credential name were accepted")
            } catch {
                assert(error.localizedDescription.contains("Shared credential conflict"))
            }
            let after = try model.vault.snapshot()
            let afterBytes = try Data(contentsOf: model.vault.file)
            assert(after == before && afterBytes == beforeBytes)
        }
        backup.restoredCredentials[0].title = "Recovered"
        let plan = try model.prepareRestore(backup, selected: [], keyBindings: [:],
                                            options: .init(restorePasswords: true, replacePasswords: true))
        try model.applyRestore(plan)
        let restored = try model.vault.credential(original.id)
        let untouched = try model.vault.credential(other.id)
        assert(restored.title == "Recovered" && restored.password == "backup-fixture")
        assert(untouched == other)
    }

    static func oversizedVaultPreservesOriginal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty-vault-limit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = VaultStore(directory: directory)
        try vault.initialize(masterPassword: nil)
        let id = UUID()
        try vault.write(id: id, password: "preserved-fixture")
        let before = try vault.snapshot()
        let beforeBytes = try Data(contentsOf: vault.file)
        var oversized = before
        oversized.credentials = [
            SavedCredential(title: "Oversized", username: String(repeating: "u", count: 48_000_000), password: "fixture")
        ]
        do {
            try vault.replace(oversized)
            preconditionFailure("An unreadable oversized vault was written")
        } catch {
            assert(error.localizedDescription.contains("64 MB"))
        }
        let after = try vault.snapshot()
        let afterBytes = try Data(contentsOf: vault.file)
        assert(after == before && afterBytes == beforeBytes)
        let reopened = VaultStore(directory: directory)
        let preserved = try reopened.read(id: id)
        assert(reopened.loadError == nil && preserved == "preserved-fixture")
    }

    static func partialRestoreDoesNotRequireVault() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty-restore-partial-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultFile = directory.appendingPathComponent("password-vault.json")
        let damaged = Data("invalid-disposable-vault".utf8)
        try damaged.write(to: vaultFile)
        let model = AppModel(store: ProfileStore(directory: directory))
        assert(model.vault.loadError != nil)
        var files = SessionProfile()
        files.connectionType = .files; files.name = "Selected Files"
        var ssh = SessionProfile()
        ssh.name = "Excluded SSH"; ssh.host = "excluded.invalid"; ssh.user = "tester"
        let configuration = ConfigurationBackup(sessions: [files, ssh].map {
            PortableSession($0, keyName: nil, keyFingerprint: nil)
        }, folders: [])
        let backup = try BackupArchive.decode(BackupArchive.encode(
            FullBackup(configuration: configuration, passwords: [
                BackupPassword(sessionID: ssh.id, password: "excluded-fixture")
            ]), masterPassword: "fixture"), masterPassword: "fixture")
        let plan = try model.prepareRestore(backup, selected: [files.id], keyBindings: [:], options: .init(restorePasswords: true))
        try model.applyRestore(plan)
        let vaultBytes = try Data(contentsOf: vaultFile)
        assert(model.profiles.map(\.id) == [files.id])
        assert(model.vault.loadError != nil && vaultBytes == damaged)
    }

    static func unchangedVaultIsNotRewritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty-restore-unchanged-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = SessionProfile()
        profile.host = "unchanged.invalid"; profile.user = "tester"; profile.savePassword = true
        let vault = VaultStore(directory: directory)
        try vault.initialize(masterPassword: nil)
        try vault.write(id: profile.id, password: "unchanged-fixture")
        let store = ProfileStore(directory: directory)
        try store.save([profile])
        let model = AppModel(store: store)
        let connection = SSHConnection(profile: profile, manual: true, credentials: model.vault, deferredStart: true)
        model.tabs = [connection]
        let beforeBytes = try Data(contentsOf: model.vault.file)
        let configuration = ConfigurationBackup(sessions: [
            PortableSession(profile, keyName: nil, keyFingerprint: nil)
        ], folders: [])
        let backup = try BackupArchive.decode(BackupArchive.encode(
            FullBackup(configuration: configuration, passwords: [
                BackupPassword(sessionID: profile.id, password: "unchanged-fixture")
            ]), masterPassword: "fixture"), masterPassword: "fixture")
        let plan = try model.prepareRestore(backup, selected: [profile.id], keyBindings: [:], options: .init(restorePasswords: true))
        try model.applyRestore(plan)
        let afterBytes = try Data(contentsOf: model.vault.file)
        assert(beforeBytes == afterBytes, "Restoring unchanged secrets rewrote the vault")
        assert(connection.status == "Restored", "Unchanged secrets revoked authentication")
        try model.vault.write(id: profile.id, password: "changed-after-review")
        do {
            try model.applyRestore(plan)
            preconditionFailure("A stale no-op restore plan was accepted after vault changes")
        } catch {
            assert(error.localizedDescription.contains("Password storage changed"))
        }
    }
}
