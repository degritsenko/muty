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
    @FocusState private var focus: PasswordFocus?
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

    private var options: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Back Up")
            Text("Sessions, folders, bookmarks, Button Bars, global settings and Syntax Highlighting are always included.")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Include saved passwords", isOn: $includePasswords)
                    .focused($focus, equals: .includePasswords)
                    .help("Includes shared credentials and saved passphrases for exported keys.")
                Toggle("Include all SSH private keys", isOn: $includeKeys)
                    .focused($focus, equals: .includeKeys)
            }
            .toggleStyle(.checkbox)
            Divider()
            VStack(alignment: .leading, spacing: SettingsStyle.rowSpacing) {
                Text("Backups are encrypted. The backup password can differ from your master password.")
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.callout).foregroundStyle(.secondary)
                RevealablePasswordField("Backup password", text: $password, focus: $focus, confirmation: $confirmation,
                                        confirmationTitle: "Confirm backup password", showTitles: true)
                    .labelsHidden()
                if password.utf8.count > 1024 {
                    Text("Backup password exceeds 1024 UTF-8 bytes.").font(.caption).foregroundStyle(.secondary)
                } else if !confirmation.isEmpty && !password.utf8.elementsEqual(confirmation.utf8) {
                    Text("Passwords do not match.").font(.caption).foregroundStyle(.secondary)
                }
                Text("Keep this password separately. Without it, the backup cannot be restored.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if busy { ProgressView(model.backupProgress ?? "Writing backup…") }
            if let error { IssueLabel(error).font(.caption) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                    .focused($focus, equals: .cancel)
                Button("Save Backup…", action: export).keyboardShortcut(.defaultAction).disabled(busy || !ready)
                    .focused($focus, equals: .save)
            }
        }.padding(SettingsStyle.pageInset).frame(width: 470)
        .passwordTabOrder($focus, after: [.includePasswords, .includeKeys], canSave: ready)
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
    @FocusState private var focus: PasswordFocus?
    @ViewState private var password = ""
    @ViewState private var busy = false
    @ViewState private var error: Error?
    private var ready: Bool { !busy && !password.isEmpty && password.utf8.count <= 1024 }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Unlock Backup")
            RevealablePasswordField("Backup password", text: $password, focus: $focus)
                .settingsGroup()
            if busy { ProgressView("Decrypting…") }
            if let error {
                IssueLabel(error.localizedDescription, isFailure: !(error is ProtectedStorage.UnlockFailure))
                    .font(.caption)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                    .focused($focus, equals: .cancel)
                Button("Unlock") {
                    busy = true; error = nil
                    let secret = password; let data = backup.data
                    Task { @MainActor in
                        do {
                            var document = try await Task.detached { try BackupArchive.decode(data, masterPassword: secret) }.value
                            document.sourcePath = backup.sourcePath
                            password = ""; busy = false; dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { model.configurationImport = document }
                        } catch { self.error = error; busy = false }
                    }
                }.keyboardShortcut(.defaultAction).disabled(!ready)
                    .focused($focus, equals: .save)
            }
        }.padding(SettingsStyle.pageInset).frame(width: 400)
        .passwordTabOrder($focus, canSave: ready, hasConfirmation: false)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onDisappear { password = "" }
    }
}
