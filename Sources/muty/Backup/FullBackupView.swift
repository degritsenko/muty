import SwiftUI
import AppKit

extension AppModel {
    func beginFullBackupExport() {
        NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })?.makeKeyAndOrderFront(nil)
        fullBackupExport = true
    }
}

struct FullBackupExportView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var includePasswords = true
    @ViewState private var includeKeys = false
    @ViewState private var password = ""
    @ViewState private var confirmation = ""
    @ViewState private var busy = false
    @ViewState private var error: String?
    @ViewState private var log = BackupOperationLog()
    private var ready: Bool {
        !password.isEmpty && password.utf8.count <= 1024 && password.utf8.elementsEqual(confirmation.utf8)
    }
    var body: some View {
        Group {
            if log.started {
                BackupOperationLogView(log: log) { dismiss() }
            } else {
                options
            }
        }.interactiveDismissDisabled(log.running)
    }

    private var externalKeySessions: [SessionProfile] {
        model.profiles.filter {
            $0.connectionType.usesSSH && $0.authentication.supportsKey &&
                $0.keyID == nil && $0.identityFile?.isEmpty == false
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Back Up")
            SettingsSection {
                SettingsSwitch("Include passwords", isOn: $includePasswords)
                Text("Sessions, folders, bookmarks, Button Bar, global settings and Syntax Highlighting are always included. Passwords include shared credentials and saved passphrases for exported keys.")
                    .font(.caption).foregroundStyle(.secondary)
                SettingsSwitch("Include SSH private keys", isOn: $includeKeys)
                Text("Includes all library keys and external session keys. External files are restored as managed copies.")
                    .font(.caption).foregroundStyle(.secondary)
                if !includeKeys && !externalKeySessions.isEmpty {
                    Text("Select a key from the SSH key library for these sessions when restoring.")
                        .font(.callout)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(externalKeySessions) { profile in
                                Text([profile.folder, profile.name].compactMap { $0 }.joined(separator: "/"))
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                    .persistentScrollIndicators()
                    .frame(height: min(CGFloat(externalKeySessions.count) * 22, 100))
                    .font(.caption)
                }
            }
            SettingsSection {
                Text("Backups are encrypted. The backup password can differ from your master password.")
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.callout).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Backup password").font(.callout)
                    RevealablePasswordField("Backup password", text: $password).labelsHidden()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Confirm backup password").font(.callout)
                    RevealablePasswordField("Confirm backup password", text: $confirmation).labelsHidden()
                }
                if password.utf8.count > 1024 {
                    Text("Backup password exceeds 1024 UTF-8 bytes.").font(.caption).foregroundStyle(.red)
                } else if !confirmation.isEmpty && !password.utf8.elementsEqual(confirmation.utf8) {
                    Text("Passwords do not match.").font(.caption).foregroundStyle(.red)
                }
                Text("Keep this password separately. Without it, the backup cannot be restored.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if busy { ProgressView(model.backupProgress ?? "Writing backup…") }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("Save Backup…", action: export).keyboardShortcut(.defaultAction).disabled(busy || !ready)
            }
        }.padding(SettingsStyle.pageInset).frame(width: 470)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onDisappear { password = ""; confirmation = "" }
    }
    private func export() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "dd-MM-yyyy"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "muty-backup-" + formatter.string(from: Date()) + ".mutybackup"
        panel.animationBehavior = .none
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true; error = nil
        log.start("Back Up", path: url.path)
        let master = password
        Task { @MainActor in
            do {
                let backup = try await model.makeFullBackup(includePasswords: includePasswords, includeKeys: includeKeys, progress: { log.append($0) })
                let count = backup.passwords.count + (backup.credentials?.count ?? 0)
                log.append("Encrypting backup…")
                let data = try await Task.detached {
                    try BackupArchive.encode(backup, masterPassword: master)
                }.value
                log.append("Writing backup file…")
                try await Task.detached { try ProtectedStorage.write(data, to: url) }.value
                log.finish("Backup complete: \(backup.configuration.sessions.count) sessions and \(count) passwords saved.")
                password = ""; confirmation = ""; busy = false
            } catch {
                password = ""; confirmation = ""; busy = false
                log.fail(error)
            }
        }
    }
}

struct BackupUnlockView: View {
    let model: AppModel
    let backup: LockedBackup
    @Environment(\.dismiss) private var dismiss
    @ViewState private var password = ""
    @ViewState private var busy = false
    @ViewState private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Unlock Backup")
            RevealablePasswordField("Backup password", text: $password)
                .settingsGroup()
            if busy { ProgressView("Decrypting…") }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("Unlock") {
                    busy = true; error = nil
                    let secret = password; let data = backup.data
                    Task { @MainActor in
                        do {
                            var document = try await Task.detached { try BackupArchive.decode(data, masterPassword: secret) }.value
                            document.sourcePath = backup.sourcePath
                            password = ""; busy = false; dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { model.configurationImport = document }
                        } catch { self.error = error.localizedDescription; busy = false }
                    }
                }.keyboardShortcut(.defaultAction).disabled(busy || password.isEmpty || password.utf8.count > 1024)
            }
        }.padding(SettingsStyle.pageInset).frame(width: 400)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onDisappear { password = "" }
    }
}
