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
    @ViewState private var restore = RestoreOptions(restorePasswords: true, restoreKeys: true)
    @ViewState private var showingKeys = false
    @ViewState private var error: String?
    @ViewState private var log = BackupOperationLog()
    private var additions: [BackupKey] { backup.newKeys(in: model.keyLibrary.keys) }
    private var bindings: [UUID: UUID] {
        var matches: [UUID: UUID] = [:]
        for entry in backup.sessions {
            if let fingerprint = entry.keyFingerprint, fingerprint.hasPrefix("SHA256:"),
               let key = model.keyLibrary.keys.first(where: { $0.fingerprint == fingerprint && $0.available }) {
                matches[entry.id] = key.id
            }
        }
        if restore.restoreKeys {
            for key in additions {
                for id in key.sessions { matches[id] = key.id }
            }
        }
        return matches
    }
    private var hasPassphrases: Bool { restore.restoreKeys && additions.contains { $0.passphrase != nil } }
    private var hasSettings: Bool { backup.restoredSettings != nil || backup.restoredHighlights != nil }
    private var hasSessions: Bool { !backup.sessions.isEmpty || !backup.folders.isEmpty }
    private var hasPasswords: Bool {
        !backup.restoredPasswords.isEmpty || !backup.restoredCredentials.isEmpty || hasPassphrases
    }
    private func canRestoreExtras(_ scope: RestoreOptions.Selection, plan: ConfigurationImportPlan) -> Bool {
        (restore.restoreSettings && hasSettings) ||
        (restore.restoreButtonBar && backup.buttonBar != nil) ||
        !scope.keys.isEmpty || scope.hasSecrets ||
        (try? SFTPBookmarks.shared.prepareMerge(backup.restoredBookmarks, mapping: restore.restoreSessions ? plan.sessionMapping : nil)) != nil
    }

    private func counts(new: Int, existing: Int) -> String {
        if new == 0 { return existing == 0 ? "" : "\(existing) existing" }
        return existing == 0 ? "\(new) new" : "\(new) new · \(existing) existing"
    }

    private func passwordCounts(_ plan: ConfigurationImportPlan, scope: RestoreOptions.Selection) -> (label: String, existing: Int) {
        let sessions = plan.sessionMapping.compactMap { id, destination in
            scope.ids.contains(id) && backup.restoredPasswords[id] != nil ? destination : nil
        }
        let total = sessions.count + scope.credentials.count + scope.keys.filter { $0.passphrase != nil }.count
        guard !model.vault.isLocked else { return ("\(total) · Vault locked", 0) }
        let saved = model.vault.savedSessionIDs
        let local = model.vault.credentials
        let existing = sessions.filter(saved.contains).count + scope.credentials.filter { entry in
            local.contains { $0.id == entry.id || $0.title.caseInsensitiveCompare(entry.title) == .orderedSame }
        }.count
        return (total == 0 ? "None applicable" : counts(new: total - existing, existing: existing), existing)
    }

    private var keyOptions: some View {
        let keys = backup.restoredKeys
        let newIDs = Set(additions.map(\.id))
        return HStack {
            Toggle("SSH Keys", isOn: newIDs.isEmpty ? .constant(false) : $restore.restoreKeys)
                .disabled(newIDs.isEmpty)
            Spacer()
            if keys.count > 1 {
                Button(counts(new: newIDs.count, existing: keys.count - newIDs.count)) { showingKeys = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showingKeys) {
                        List(keys) { key in
                            HStack {
                                Text(key.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(key.name)
                                Spacer()
                                Text(newIDs.contains(key.id) ? "New" : "Already exists").foregroundStyle(.secondary)
                            }
                        }.frame(width: 320, height: min(240, CGFloat(keys.count) * 32 + 16))
                    }
            } else if let key = keys.first {
                Text(key.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(key.name)
                if newIDs.isEmpty { Text("· Already exists").foregroundStyle(.secondary) }
            } else {
                Text("None in backup").foregroundStyle(.secondary)
            }
        }
    }

    private func categories(plan: ConfigurationImportPlan, skipped: Int, scope: RestoreOptions.Selection) -> some View {
        let passwords = passwordCounts(plan, scope: scope)
        let conflict = restore.restorePasswords && passwords.existing > 0
        return VStack(alignment: .leading, spacing: 12) {
            if hasSessions {
                HStack {
                    Toggle("Sessions", isOn: $restore.restoreSessions)
                    Spacer()
                    if restore.restoreSessions && !backup.sessions.isEmpty {
                        let summary = counts(new: plan.profiles.count, existing: plan.existingIDs.count)
                        if !summary.isEmpty { Text(summary).foregroundStyle(.secondary) }
                        if skipped > 0 {
                            Text((summary.isEmpty ? "" : "· ") + "\(skipped) skipped").foregroundStyle(.orange)
                                .help("Check for conflicting sessions, missing SSH keys or unavailable jump hosts.")
                        }
                    }
                }
            }
            if hasPasswords {
                HStack {
                    Toggle(hasPassphrases ? "Saved Passwords and Key Passphrases" : "Saved Passwords",
                           isOn: $restore.restorePasswords)
                    Spacer()
                    Text(passwords.label).foregroundStyle(.secondary)
                }
                if conflict {
                    Toggle("Replace existing passwords", isOn: $restore.replacePasswords).padding(.leading, 20)
                }
            }
            keyOptions
            if let bars = backup.buttonBar {
                HStack {
                    Toggle("Button Bars", isOn: $restore.restoreButtonBar)
                    Spacer()
                    let sets = bars.sets.count == 1 ? "1 set" : "\(bars.sets.count) sets"
                    let buttons = bars.buttons.count == 1 ? "1 button" : "\(bars.buttons.count) buttons"
                    Text("\(sets) · \(buttons)").foregroundStyle(.secondary)
                }
                .help("Replace all sets, commands and folder assignments.")
            }
            if hasSettings {
                Toggle("Global Settings", isOn: $restore.restoreSettings)
                    .help("Restore General, Terminal and Syntax Highlighting settings.")
            }
        }
        .toggleStyle(.checkbox)
        .onChange(of: restore.restoreSessions) { _, enabled in
            if !enabled {
                restore.restorePasswords = false
                restore.restoreKeys = false
            }
        }
        .onChange(of: conflict) { _, present in
            if !present { restore.replacePasswords = false }
        }
    }

    var body: some View {
        Group {
            if log.started {
                BackupOperationLogView(log: log) { dismiss() }
            } else {
                options.frame(width: 460)
            }
        }.interactiveDismissDisabled(log.running)
    }

    private var options: some View {
        let ids = Set(backup.sessions.map(\.id))
        let bindings = self.bindings
        let plan = ConfigurationImportPlan(backup: backup, existing: model.profiles, selected: ids,
                                           keyBindings: bindings, availableKeys: Set(bindings.values))
        var options = restore
        if restore.restoreSessions {
            options.skippedSessions = plan.notes.filter { !plan.existingIDs.contains($0.key) }
        }
        let scope = options.selection(in: backup, requested: ids, existing: model.profiles,
                                      bindings: bindings, newKeys: additions)
        let existingFolders = Set(model.folders)
        let newFolders = backup.folders.compactMap(SessionProfile.canonicalFolder).contains { !existingFolders.contains($0) }
        let hasChanges = (restore.restoreSessions && (!plan.profiles.isEmpty || newFolders)) ||
            canRestoreExtras(scope, plan: plan)
        return VStack(alignment: .leading, spacing: 16) {
            SettingsPageTitle("Restore Backup")
            categories(plan: plan, skipped: options.skippedSessions.count, scope: scope)
            Divider()
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore") {
                    let restorePlan: AppModel.ConfigurationRestorePlan
                    do {
                        restorePlan = try model.prepareRestore(backup, selected: ids, keyBindings: bindings, options: options)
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
                }.disabled(model.readOnly || !hasChanges)
            }
        }.padding(SettingsStyle.pageInset)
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
