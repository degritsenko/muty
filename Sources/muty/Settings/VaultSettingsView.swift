import SwiftUI
import AppKit

enum VaultAccessMode { case setup, unlock, change }

extension VaultStore {
    var masterPasswordActionTitle: String {
        isProtected ? "Change Master Password" : "Set Master Password"
    }

    @MainActor func ensureAvailable() throws {
        if let loadError { throw MutyError("Password storage is unavailable: " + loadError) }
        if needsSetup || isLocked {
            guard showAccessDialog(mode: needsSetup ? .setup : .unlock) else { throw MutyError("Password storage was not unlocked.") }
        }
    }
    @MainActor @discardableResult func showAccessDialog(mode: VaultAccessMode) -> Bool {
        let panel = NativeVaultPanel(vault: self, mode: mode)
        defer { panel.clearSecrets() }
        return panel.run() == .OK
    }
}

struct CredentialsSettingsView: View {
    private struct Entry: Identifiable {
        let id: UUID
        let title: String
        let username: String
        let host: String
        let shared: Bool
    }
    let model: AppModel
    let vault: VaultStore
    @ViewState private var selected: UUID?
    @ViewState private var search = ""
    @ViewState private var filter = "All"
    @ViewState private var editing: SavedCredential?
    @ViewState private var editingSession: ProfileDraft?
    @ViewState private var error: String?

    private var entries: [Entry] {
        let savedIDs = vault.savedSessionIDs
        let shared = vault.credentials.map { Entry(id: $0.id, title: $0.title, username: $0.username, host: "", shared: true) }
        let sessions = model.profiles.filter { $0.credentialID == nil && savedIDs.contains($0.id) }
            .map { Entry(id: $0.id, title: $0.name, username: $0.user, host: $0.displayEndpoint(includeUser: false), shared: false) }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (shared + sessions).filter { item in
            (filter == "All" || (filter == "Shared" ? item.shared : !item.shared)) &&
            (query.isEmpty || [item.title, item.username, item.host].contains { $0.localizedStandardContains(query) })
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    @ViewBuilder private func actions(for entry: Entry) -> some View {
        if entry.shared {
            Button("Edit…") { action { editing = try vault.credential(entry.id) } }.dialogTabStop()
            Button("Delete…") { model.deleteSharedCredential(entry.id) }.dialogTabStop()
        } else if let profile = model.profiles.first(where: { $0.id == entry.id }) {
            ChangeSessionPasswordButton(model: model, profile: profile)
            Button("Forget Saved Password…") { model.forgetSavedPassword(profile) }.dialogTabStop()
            Button("Session Settings…") { editingSession = ProfileDraft(profile) }.dialogTabStop()
        }
    }

    var body: some View {
        let visibleEntries = entries
        let selection = visibleEntries.first { $0.id == selected }
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            HStack {
                SettingsPageTitle("Credentials")
                Spacer()
                if !vault.needsSetup && vault.loadError == nil {
                    let status = vault.isLocked ? "Locked" : (vault.isProtected ? "Unlocked" : "No master password")
                    Label(status, systemImage: vault.isLocked ? "lock" : "lock.open")
                        .font(.body).foregroundStyle(.secondary)
                }
                if vault.needsSetup || vault.isLocked {
                    Button(vault.needsSetup ? "Set Up…" : "Unlock…") { ModalPresentation.schedule { action { try vault.ensureAvailable() } } }.dialogTabStop()
                } else {
                    Menu {
                        Button(vault.masterPasswordActionTitle + "…") {
                            ModalPresentation.schedule { _ = vault.showAccessDialog(mode: .change) }
                        }
                        if vault.isProtected {
                            Button("Disable Master Password…") {
                                guard model.confirm("Disable Master Password?",
                                    text: "Saved passwords will remain available with automatic unlock. Anyone who copies the vault file will be able to recover them.",
                                    action: "Disable") else { return }
                                action { try vault.changeProtection(masterPassword: nil) }
                            }.disabled(model.readOnly)
                            Divider()
                            Button("Lock") { model.lockPasswordStorage() }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }.dialogTabStop().menuStyle(.borderlessButton).fixedSize()
                        .help("Password storage protection")
                }
            }
            if let problem = vault.loadError { IssueLabel(problem).textSelection(.enabled) }
            else if vault.needsSetup { Text("New local password storage. Existing Keychain passwords are not imported.").foregroundStyle(.secondary) }
            else if vault.isLocked { Text("Unlock to access saved credentials.").foregroundStyle(.secondary) }
            else {
                SettingsSearchField(placeholder: "Search name, username or host", text: $search).dialogTabStop()
                    .frame(height: 24)
                Picker("Show", selection: $filter) {
                    Text("All").tag("All")
                    Text("Sessions").tag("Sessions")
                    Text("Shared").tag("Shared")
                }.dialogTabStop().pickerStyle(.segmented).labelsHidden()
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(visibleEntries.count) entries").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if filter == "Shared" {
                                Button {
                                    editing = SavedCredential(title: "", username: NSUserName(), password: "")
                                } label: {
                                    Label("Add…", systemImage: "plus")
                                }.dialogTabStop().disabled(model.readOnly)
                                    .help("Add shared credential").accessibilityLabel("Add shared credential")
                            }
                        }
                        List(visibleEntries, selection: $selected) { item in
                            HStack(spacing: 8) {
                                Image(systemName: item.shared ? "person.2" : "terminal")
                                    .foregroundStyle(.secondary).frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).lineLimit(1)
                                    Text(item.shared ? item.username : "\(item.username)@\(item.host)")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }.padding(.vertical, 2).tag(item.id)
                        }.dialogTabStop().listStyle(.plain)
                        .contextMenu(forSelectionType: UUID.self) { ids in
                            if ids.count == 1, let entry = visibleEntries.first(where: { ids.contains($0.id) }) {
                                actions(for: entry).disabled(model.readOnly)
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                        .persistentListScroller()
                        .scrollContentBackground(.hidden)
                        .overlay {
                            if visibleEntries.isEmpty {
                                Text(search.isEmpty ? "No saved credentials." : "No matches.")
                                    .foregroundStyle(.secondary).allowsHitTesting(false)
                            }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Spacer().frame(width: SettingsStyle.sectionSpacing)
                    VStack(alignment: .leading, spacing: SettingsStyle.rowSpacing) {
                        if let selection {
                            Label(selection.shared ? "Shared Credential" : "Session Password",
                                  systemImage: selection.shared ? "person.2" : "terminal")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(selection.title).font(.title3.bold()).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Username").font(.caption).foregroundStyle(.secondary)
                                Text(selection.username).textSelection(.enabled)
                            }
                            if !selection.shared {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Host").font(.caption).foregroundStyle(.secondary)
                                    Text(selection.host).textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Divider()
                            SavedPasswordView(vault: vault, passwordID: selection.id).id(selection.id)
                            if selection.shared {
                                HStack { actions(for: selection) }.disabled(model.readOnly)
                            } else {
                                VStack(alignment: .leading, spacing: 6) { actions(for: selection) }.disabled(model.readOnly)
                            }
                        } else {
                            Spacer()
                            Image(systemName: "key.horizontal").font(.largeTitle).foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity)
                            Text("Select an entry to view its saved password.")
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                        }
                        Spacer(minLength: 0)
                    }
                    .settingsGroup()
                    .frame(width: 270, alignment: .topLeading)
                }.frame(maxHeight: .infinity)
            }
            if let error { IssueLabel(error).font(.caption) }
        }.padding(SettingsStyle.pageInset)
        .sheetWithoutAnimation(item: $editing) { CredentialEditor(model: model, credential: $0) }
        .sheetWithoutAnimation(item: $editingSession) { ProfileEditor(model: model, draft: $0) }
        .onChange(of: search) { _, _ in selected = nil }
        .onChange(of: filter) { _, _ in selected = nil }
        .onChange(of: vault.isLocked) { _, locked in
            if locked { selected = nil }
        }
    }
    private func action(_ work: () throws -> Void) { do { try work(); error = nil } catch { self.error = error.localizedDescription } }
}

private struct CredentialEditor: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var value: SavedCredential
    @ViewState private var confirmation: String
    @ViewState private var error: String?
    @FocusState private var focus: PasswordFocus?
    private var ready: Bool { !value.password.isEmpty && value.password.utf8.elementsEqual(confirmation.utf8) }

    init(model: AppModel, credential: SavedCredential) {
        self.model = model; _value = State(initialValue: credential); _confirmation = State(initialValue: credential.password)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Shared Credential")
            SettingsSection {
                TextField("Name", text: $value.title).focused($focus, equals: .name)
                TextField("Username", text: $value.username).focused($focus, equals: .username)
                RevealablePasswordField("Password", text: $value.password, focus: $focus, confirmation: $confirmation)
            }
            Text("Changes apply to all linked sessions on their next connection.").font(.caption).foregroundStyle(.secondary)
            if let error { IssueLabel(error).font(.caption) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).focused($focus, equals: .cancel)
                Button("Save") {
                    do { try model.saveSharedCredential(value); dismiss() } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(!ready).focused($focus, equals: .save)
            }
        }.padding(SettingsStyle.pageInset).frame(width: 440)
        .passwordTabOrder($focus, after: [.name, .username], canSave: ready)
        .onDisappear { value.password = ""; confirmation = "" }
    }
}

struct ChangeSessionPasswordButton: View {
    let model: AppModel
    let profile: SessionProfile

    var body: some View {
        Button("Change Password…") {
            ModalPresentation.schedule {
                let panel = SessionPasswordPanel(profile: profile) { password in
                    try model.replaceSavedPassword(for: profile, with: password)
                }
                panel.run()
            }
        }.dialogTabStop()
        .disabled(model.readOnly || !profile.savePassword || profile.credentialID != nil ||
                  !profile.connectionType.usesSSH || !profile.authentication.supportsPassword)
    }
}

struct SavedPasswordView: View {
    let vault: VaultStore
    let passwordID: UUID
    @ViewState private var revealedPassword: String?
    @ViewState private var copiedChange: Int?

    private func savedPassword() throws -> String {
        try vault.ensureAvailable()
        guard let password = try vault.read(id: passwordID) else {
            throw MutyError("No saved password is available.")
        }
        return password
    }

    private func copyPassword(_ password: String) {
        let item = NSPasteboardItem()
        guard item.setString(password, forType: .string),
              item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) else {
            reportUnavailable("Could not prepare the password for copying.")
            return
        }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.writeObjects([item]) else {
            reportUnavailable("Could not copy the password.")
            return
        }
        copiedChange = board.changeCount
    }

    private func reportUnavailable(_ message: String) {
        ModalPresentation.schedule {
            ConfirmationPanel(title: "Password Unavailable", text: message, buttons: ["OK"]).run()
        }
    }

    private func hide() {
        revealedPassword = nil
        copiedChange = nil
    }

    var body: some View {
        LabeledContent("Password") {
            HStack {
                if let revealedPassword, !vault.isLocked {
                    Text(verbatim: revealedPassword).font(.body.monospaced())
                        .textSelection(.enabled)
                        .privacySensitive()
                } else {
                    Text("••••••••").accessibilityLabel("Saved password")
                }
                Button {
                    if revealedPassword != nil {
                        hide()
                    } else {
                        do {
                            revealedPassword = try savedPassword()
                        } catch {
                            reportUnavailable(error.localizedDescription)
                        }
                    }
                } label: {
                    Image(systemName: revealedPassword == nil ? "eye" : "eye.slash")
                }.dialogTabStop()
                .buttonStyle(.borderless)
                .help(revealedPassword == nil ? "Show password" : "Hide password")
                .accessibilityLabel(revealedPassword == nil ? "Show password" : "Hide password")
                if let revealedPassword, !vault.isLocked {
                    Button { copyPassword(revealedPassword) } label: {
                        Image(systemName: copiedChange == nil ? "doc.on.doc" : "checkmark.circle.fill")
                            .foregroundStyle(Color.secondary)
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, value: copiedChange ?? 0)
                            .frame(width: 20, height: 20)
                    }.dialogTabStop()
                    .buttonStyle(.borderless)
                    .help("Copy password")
                    .accessibilityLabel(copiedChange == nil ? "Copy password" : "Password copied")
                    .task(id: copiedChange) {
                        guard copiedChange != nil else { return }
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        copiedChange = nil
                    }
                }
            }
        }
        .task(id: revealedPassword) {
            guard revealedPassword != nil else { return }
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            hide()
        }
        .onChange(of: vault.isLocked) { _, locked in
            if locked { hide() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hide() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hide() }
        .onDisappear { hide() }
    }
}

struct CredentialSelectionView: View {
    let vault: VaultStore
    @Binding var credentialID: UUID?
    var sessionCredentialsTitle = "Session credentials"
    var autoSelectOnlyCredential = false

    var body: some View {
        if vault.isLocked || vault.needsSetup {
            HStack {
                Text(credentialID == nil ? sessionCredentialsTitle : "Shared credential selected")
                Spacer()
                Button(vault.needsSetup ? "Set Up Credentials…" : "Unlock Credentials…") { try? vault.ensureAvailable() }.dialogTabStop()
            }
        } else {
            Picker("Credentials", selection: $credentialID) {
                Text(sessionCredentialsTitle).tag(nil as UUID?)
                ForEach(vault.credentials) { Text($0.title).tag(Optional($0.id)) }
                if let credentialID, !vault.credentials.contains(where: { $0.id == credentialID }) { Text("Missing credential").tag(Optional(credentialID)) }
            }.dialogTabStop()
            .onAppear { selectOnlyCredentialIfNeeded() }
            .onChange(of: vault.credentials.map(\.id)) { _, _ in selectOnlyCredentialIfNeeded() }
        }
    }

    private func selectOnlyCredentialIfNeeded() {
        guard autoSelectOnlyCredential, credentialID == nil, vault.credentials.count == 1 else { return }
        credentialID = vault.credentials[0].id
    }
}
