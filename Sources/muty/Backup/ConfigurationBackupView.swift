import SwiftUI
import AppKit

extension AppModel {
    func chooseConfigurationImport(restoringBackup: Bool = false) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.title = restoringBackup ? "Restore Backup" : "Import Configuration"
        panel.prompt = restoringBackup ? "Open Backup" : "Import"
        panel.message = restoringBackup ? "Choose a muty backup. You can review sessions and passwords before restoring." : "Choose a muty configuration file."
        panel.animationBehavior = .none
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let data = try await Task.detached { try ProtectedStorage.load(url) }.value
                let isEncrypted = try await Task.detached { try BackupArchive.encrypted(data) }.value
                NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })?.makeKeyAndOrderFront(nil)
                if isEncrypted { lockedBackup = LockedBackup(data: data, sourcePath: url.path) }
                else {
                    var document = try await Task.detached { try BackupArchive.decode(data) }.value
                    document.sourcePath = url.path
                    configurationImport = document
                }
            }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

struct ConfigurationImportView: View {
    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    let backup: ConfigurationBackup
    @ViewState private var selected: Set<UUID>
    @ViewState private var bindings: [UUID: UUID]
    @ViewState private var restore = RestoreOptions(restorePasswords: true, restoreKeys: true, restoreBookmarks: true)
    @ViewState private var bulkKey: UUID?
    @ViewState private var error: String?
    @ViewState private var log = BackupOperationLog()
    private var additions: [BackupKey] { backup.newKeys(in: model.keyLibrary.keys) }
    private var keys: [SSHKeyRecord] {
        model.keyLibrary.keys.filter { $0.pendingDeletion != true } + (restore.restoreKeys ? additions.map(\.record) : [])
    }
    private var hasPassphrases: Bool { restore.restoreKeys && additions.contains { $0.passphrase != nil } }
    private var canRestoreExtras: Bool {
        (restore.restoreBookmarks && !backup.restoredBookmarks.isEmpty) || (restore.restoreKeys && !additions.isEmpty)
    }
    init(model: AppModel, backup: ConfigurationBackup) {
        self.model = model; self.backup = backup
        _selected = State(initialValue: Set(backup.sessions.map(\.id)))
        var matches: [UUID: UUID] = [:]
        for entry in backup.sessions {
            if let fingerprint = entry.keyFingerprint, fingerprint.hasPrefix("SHA256:"),
               let key = model.keyLibrary.keys.first(where: { $0.fingerprint == fingerprint && $0.pendingDeletion != true }) {
                matches[entry.id] = key.id
            }
        }
        for key in backup.newKeys(in: model.keyLibrary.keys) {
            for id in key.sessions { matches[id] = key.id }
        }
        _bindings = State(initialValue: matches)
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
        let keys = self.keys
        let available = Set(keys.map(\.id))
        let plan = ConfigurationImportPlan(backup: backup, existing: model.profiles, selected: selected,
                                           keyBindings: bindings, availableKeys: available)
        let unmapped = backup.sessions.filter {
            selected.contains($0.id) && $0.connectionType.usesSSH && $0.authentication.supportsKey &&
                !plan.existingIDs.contains($0.id) && bindings[$0.id].map(available.contains) != true
        }
        let validKey = Binding<UUID?>(get: { bulkKey.flatMap { available.contains($0) ? $0 : nil } },
                                      set: { bulkKey = $0 })
        return VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle((backup.restoredPasswords.isEmpty && backup.restoredCredentials.isEmpty && backup.restoredKeys.isEmpty && backup.restoredBookmarks.isEmpty) ? "Import muty Configuration" : "Restore muty Backup")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    SettingsSection {
                        Text("\(plan.profiles.count) ready · \(plan.existingIDs.count) already exist · \(selected.count - plan.profiles.count - plan.existingIDs.count) need attention")
                        Text("Existing session settings stay unchanged. No connections will start.").font(.caption).foregroundStyle(.secondary)
                        if !backup.restoredBookmarks.isEmpty {
                            SettingsSwitch("Merge SFTP and Files bookmarks", isOn: $restore.restoreBookmarks)
                        }
                        if !additions.isEmpty {
                            SettingsSwitch("Restore SSH private keys (\(additions.count) new)", isOn: $restore.restoreKeys)
                            Text("External keys become managed copies. Select all sessions to include unused keys.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !backup.restoredPasswords.isEmpty || !backup.restoredCredentials.isEmpty || hasPassphrases {
                            SettingsSwitch(hasPassphrases ? "Restore passwords and key passphrases" : "Restore passwords from backup", isOn: $restore.restorePasswords)
                            Text("Backup contains \(backup.restoredPasswords.count) session passwords and \(backup.restoredCredentials.count) shared credentials.")
                                .font(.caption).foregroundStyle(.secondary)
                            if restore.restorePasswords {
                                SettingsSwitch("Replace existing passwords", isOn: $restore.replacePasswords)
                                Text("Existing passwords are kept by default. Partial selection restores only shared credentials referenced by selected sessions. All credentials, including unused ones, are restored when all sessions are selected.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let buttonBar = backup.buttonBar {
                            SettingsSwitch("Restore Button Bar (\(buttonBar.sets.count) sets, \(buttonBar.buttons.count) buttons)", isOn: $restore.restoreButtonBar)
                            Text("Replaces current button sets, commands and folder assignments.").font(.caption).foregroundStyle(.secondary)
                        }
                        if !unmapped.isEmpty && !keys.isEmpty {
                            HStack {
                                Picker("Key for unmapped sessions", selection: validKey) {
                                    Text("Select a key").tag(nil as UUID?)
                                    ForEach(keys) { Text($0.name).tag(Optional($0.id)) }
                                }
                                Button("Apply") {
                                    guard let id = validKey.wrappedValue else { return }
                                    for entry in unmapped { bindings[entry.id] = id }
                                }.disabled(validKey.wrappedValue == nil)
                            }
                        }
                    }
                    ForEach(backup.sessions) { entry in
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle(isOn: Binding(get: { selected.contains(entry.id) }, set: { if $0 { selected.insert(entry.id) } else { selected.remove(entry.id) } })) {
                                Text([entry.folder, entry.name].compactMap { $0 }.joined(separator: "/"))
                            }
                            if selected.contains(entry.id) {
                                if entry.connectionType.usesSSH && entry.authentication.supportsKey && !plan.existingIDs.contains(entry.id) {
                                    Picker(entry.keyName ?? "SSH Key", selection: Binding<UUID?>(get: { bindings[entry.id].flatMap { id in available.contains(id) ? id : nil } }, set: { bindings[entry.id] = $0 })) {
                                        Text("Select a registered key").tag(nil as UUID?)
                                        ForEach(keys) { Text($0.name).tag(Optional($0.id)) }
                                    }
                                }
                                if let note = plan.notes[entry.id] { Text(note).font(.caption).foregroundStyle(.secondary) }
                            }
                        }.padding(.vertical, 3)
                    }
                }.padding(4)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentScrollIndicators(controlSize: .small)
            .onChange(of: available) { _, ids in
                if let id = bulkKey, !ids.contains(id) { bulkKey = nil }
            }
            Divider()
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                if !backup.sessions.isEmpty {
                    Button("Select All") { selected = Set(backup.sessions.map(\.id)) }
                        .disabled(selected.count == backup.sessions.count)
                    Button("Deselect All") { selected.removeAll() }.disabled(selected.isEmpty)
                    Text("\(selected.count) selected").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import") {
                    let restorePlan: AppModel.ConfigurationRestorePlan
                    do {
                        restorePlan = try model.prepareRestore(backup, selected: selected, keyBindings: bindings, options: restore)
                        guard model.confirm("Restore Backup?", text: restorePlan.summary, action: restorePlan.requiresCredentialApproval ? "Allow and Restore" : "Restore") else { return }
                    } catch {
                        self.error = error.localizedDescription
                        return
                    }
                    log.start("Restore Backup", path: backup.sourcePath)
                    Task { @MainActor in
                        await Task.yield()
                        do {
                            try model.applyRestore(restorePlan, approveCredentialLinks: restorePlan.requiresCredentialApproval, progress: { log.append($0) })
                            log.finish("Restore complete.")
                        } catch { log.fail(error) }
                    }
                }.disabled(model.readOnly || selected.count > plan.profiles.count + plan.existingIDs.count || (plan.profiles.isEmpty && backup.folders.isEmpty && !restore.restoreButtonBar && !canRestoreExtras && (!restore.restorePasswords || (backup.restoredPasswords.isEmpty && backup.restoredCredentials.isEmpty))))
            }
        }.padding(SettingsStyle.pageInset).frame(width: 680, height: 560)
    }
}
