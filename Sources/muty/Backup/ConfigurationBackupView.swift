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
    private var hasSessions: Bool { !backup.sessions.isEmpty || !backup.folders.isEmpty }
    private var hasPasswords: Bool {
        !backup.restoredPasswords.isEmpty || !backup.restoredCredentials.isEmpty || hasPassphrases
    }
    private func canRestoreExtras(_ scope: RestoreOptions.Selection) -> Bool {
        (restore.restoreSettings && backup.restoredSettings != nil) ||
        (restore.restoreHighlights && backup.restoredHighlights != nil) ||
        (restore.restoreButtonBar && backup.buttonBar != nil) ||
        (restore.restoreBookmarks && !backup.restoredBookmarks.isEmpty) ||
        !scope.keys.isEmpty || scope.hasSecrets
    }

    private func passwordConflict(_ plan: ConfigurationImportPlan, scope: RestoreOptions.Selection) -> Bool {
        guard restore.restorePasswords else { return false }
        let saved = model.vault.savedSessionIDs
        if plan.sessionMapping.contains(where: { backup.restoredPasswords[$0.key] != nil && saved.contains($0.value) }) {
            return true
        }
        let local = model.vault.credentials
        return scope.credentials.contains { entry in
            local.contains { $0.id == entry.id || $0.title.caseInsensitiveCompare(entry.title) == .orderedSame }
        }
    }

    private func categories(conflict: Bool) -> some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsSection {
                if hasSessions {
                    SettingsSwitch("Sessions", isOn: $restore.restoreSessions,
                                   hint: "Merge sessions and folders. Keep existing sessions and their order.")
                }
                if let bars = backup.buttonBar {
                    SettingsSwitch("Button Bars", isOn: $restore.restoreButtonBar,
                                   hint: "Replace all sets, commands and folder assignments (\(bars.sets.count) sets, \(bars.buttons.count) buttons).")
                }
                if !backup.restoredBookmarks.isEmpty {
                    SettingsSwitch("SFTP and Files bookmarks", isOn: $restore.restoreBookmarks,
                                   hint: "Merge bookmarks for available sessions and Files.")
                }
                if backup.restoredSettings != nil {
                    SettingsSwitch("Global settings", isOn: $restore.restoreSettings,
                                   hint: "Replace General and Terminal preferences, including startup and paste behavior.")
                }
                if let highlights = backup.restoredHighlights {
                    SettingsSwitch("Syntax Highlighting", isOn: $restore.restoreHighlights,
                                   hint: "Replace current rules with the \(highlights.rules.count) rules in this backup.")
                }
            }
            if hasPasswords || !additions.isEmpty {
                Text("Sensitive Data").font(.headline)
                SettingsSection {
                    if hasPasswords {
                        SettingsSwitch(hasPassphrases ? "Saved passwords and key passphrases" : "Saved passwords",
                                       isOn: $restore.restorePasswords,
                                       hint: restore.restoreSessions ? "Includes shared credentials used by selected sessions. Select all to include unused credentials." : "Restore shared credentials and passwords for matching local sessions.")
                        if conflict {
                            SettingsSwitch("Replace existing passwords", isOn: $restore.replacePasswords)
                        }
                    }
                    if !additions.isEmpty {
                        SettingsSwitch("SSH private keys", isOn: $restore.restoreKeys,
                                       hint: "External keys become managed copies. With Sessions off, all new keys are imported.")
                    }
                }
            }
        }
        .onChange(of: restore.restoreSessions) { _, enabled in
            if !enabled {
                restore.restorePasswords = false
                restore.restoreKeys = false
                restore.restoreBookmarks = false
            }
        }
        .onChange(of: conflict) { _, present in
            if !present { restore.replacePasswords = false }
        }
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
        let scope = restore.selection(in: backup, requested: selected, existing: model.profiles,
                                      bindings: bindings, newKeys: additions)
        let selection = scope.ids
        let plan = ConfigurationImportPlan(backup: backup, existing: model.profiles, selected: selection,
                                           keyBindings: bindings, availableKeys: available)
        let unmapped = scope.sessions.filter {
            $0.connectionType.usesSSH && $0.authentication.supportsKey &&
                !plan.existingIDs.contains($0.id) && bindings[$0.id].map(available.contains) != true
        }
        let validKey = Binding<UUID?>(get: { bulkKey.flatMap { available.contains($0) ? $0 : nil } },
                                      set: { bulkKey = $0 })
        return VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Restore Backup")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    categories(conflict: passwordConflict(plan, scope: scope))
                    if restore.restoreSessions && !backup.sessions.isEmpty {
                        Text("\(plan.profiles.count) ready · \(plan.existingIDs.count) already exist · \(selection.count - plan.profiles.count - plan.existingIDs.count) need attention")
                            .font(.headline)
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
                    ForEach(restore.restoreSessions ? backup.sessions : []) { entry in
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
                if restore.restoreSessions && !backup.sessions.isEmpty {
                    Button("Select All") { selected = Set(backup.sessions.map(\.id)) }
                        .disabled(selected.count == backup.sessions.count)
                    Button("Deselect All") { selected.removeAll() }.disabled(selected.isEmpty)
                    Text("\(selected.count) selected").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore") {
                    let restorePlan: AppModel.ConfigurationRestorePlan
                    do {
                        restorePlan = try model.prepareRestore(backup, selected: selection, keyBindings: bindings, options: restore)
                        guard confirmRestore(restorePlan) else { return }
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
                }.disabled(model.readOnly || (restore.restoreSessions && selection.count > plan.profiles.count + plan.existingIDs.count) ||
                    (!canRestoreExtras(scope) && plan.profiles.isEmpty && !(scope.allSessions && !backup.folders.isEmpty)))
            }
        }.padding(SettingsStyle.pageInset).frame(width: 680, height: 560)
    }
}

@MainActor private func confirmRestore(_ plan: AppModel.ConfigurationRestorePlan) -> Bool {
    let alert = NSAlert()
    alert.messageText = "Restore Backup?"
    let screen = NSApp.keyWindow?.screen ?? NSScreen.main
    let height = min(360, (screen?.visibleFrame.height ?? 720) * 0.45)
    let details = Text(verbatim: plan.summary)
        .lineSpacing(3)
        .textSelection(.enabled)
        .frame(width: 440, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    let contentHeight = min(height, NSHostingView(rootView: details).fittingSize.height)
    let content = NSHostingView(rootView: ScrollView { details }.frame(width: 464, height: contentHeight))
    content.setFrameSize(content.fittingSize)
    alert.accessoryView = content
    alert.addButton(withTitle: plan.requiresCredentialApproval ? "Allow and Restore" : "Restore")
    alert.addButton(withTitle: "Cancel")
    return alert.runWithoutAnimation() == .alertFirstButtonReturn
}
