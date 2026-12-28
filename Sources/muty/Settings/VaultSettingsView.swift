import SwiftUI
import AppKit

enum VaultAccessMode { case setup, unlock, change }

extension VaultStore {
    @MainActor func ensureAvailable() throws {
        if let loadError { throw MutyError("Password storage is unavailable: " + loadError) }
        if needsSetup || isLocked {
            guard showAccessDialog(mode: needsSetup ? .setup : .unlock) else { throw MutyError("Password storage was not unlocked.") }
        }
    }
    @MainActor @discardableResult func showAccessDialog(mode: VaultAccessMode) -> Bool {
        let owner = NSApp.modalWindow ?? NSApp.keyWindow
        let panel = NativeVaultPanel(vault: self, mode: mode)
        panel.positioningOwner = owner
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
            .map { Entry(id: $0.id, title: $0.name, username: $0.user, host: $0.host, shared: false) }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (shared + sessions).filter { item in
            (filter == "All" || (filter == "Shared" ? item.shared : !item.shared)) &&
            (query.isEmpty || [item.title, item.username, item.host].contains { $0.localizedStandardContains(query) })
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let visibleEntries = entries
        let selection = visibleEntries.first { $0.id == selected }
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            HStack {
                SettingsPageTitle("Credentials")
                Spacer()
                if vault.needsSetup || vault.isLocked {
                    Button(vault.needsSetup ? "Set Up…" : "Unlock…") { ModalPresentation.schedule { action { try vault.ensureAvailable() } } }
                } else {
                    Label(vault.isProtected ? "Unlocked" : "Automatic unlock", systemImage: "lock.open")
                        .font(.body).foregroundStyle(vault.isProtected ? Color.secondary : Color.orange)
                    Menu {
                        Button("Change Master Password…") { ModalPresentation.schedule { _ = vault.showAccessDialog(mode: .change) } }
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
                    }.menuStyle(.borderlessButton).fixedSize()
                        .help("Password storage protection")
                }
            }
            if let problem = vault.loadError { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            else if vault.needsSetup { Text("New local password storage. Existing Keychain passwords are not imported.").foregroundStyle(.secondary) }
            else if vault.isLocked { Text("Locked. Unlock to access saved credentials.").foregroundStyle(.secondary) }
            else {
                SettingsSearchField(placeholder: "Search name, username or host", text: $search)
                    .frame(height: 24)
                Picker("Show", selection: $filter) {
                    Text("All").tag("All")
                    Text("Sessions").tag("Sessions")
                    Text("Shared").tag("Shared")
                }.pickerStyle(.segmented).labelsHidden()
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
                                }.disabled(model.readOnly)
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
                        }.listStyle(.plain)
                        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                        .persistentScrollIndicators(controlSize: .small)
                        .scrollContentBackground(.hidden)
                        .overlay {
                            if visibleEntries.isEmpty {
                                Text(search.isEmpty ? "No saved credentials." : "No matches.")
                                    .foregroundStyle(.secondary).allowsHitTesting(false)
                            }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Spacer().frame(width: SettingsStyle.sectionSpacing)
                    VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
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
                                HStack {
                                    Button("Edit…") { action { editing = try vault.credential(selection.id) } }
                                    Button("Delete…") { model.deleteSharedCredential(selection.id) }
                                }.disabled(model.readOnly)
                            } else if let profile = model.profiles.first(where: { $0.id == selection.id }) {
                                VStack(alignment: .leading, spacing: 8) {
                                    ChangeSessionPasswordButton(model: model, profile: profile)
                                    Button("Session Settings…") { editingSession = ProfileDraft(profile) }
                                }.disabled(model.readOnly)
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
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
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
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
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
        }
        .disabled(model.readOnly || !profile.savePassword || profile.credentialID != nil ||
                  !profile.connectionType.usesSSH || !profile.authentication.supportsPassword)
    }
}

struct SavedPasswordView: View {
    let vault: VaultStore
    let passwordID: UUID
    @ViewState private var revealedPassword: String?
    @ViewState private var copiedChange: Int?
    @ViewState private var error: String?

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
            error = "Could not prepare the password for copying."
            return
        }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.writeObjects([item]) else {
            error = "Could not copy the password."
            return
        }
        copiedChange = board.changeCount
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
                            self.error = error.localizedDescription
                        }
                    }
                } label: {
                    Image(systemName: revealedPassword == nil ? "eye" : "eye.slash")
                }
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
                    }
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
        .alert("Password Unavailable", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .withoutPresentationAnimation(when: error != nil)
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
                Button(vault.needsSetup ? "Set Up Credentials…" : "Unlock Credentials…") { try? vault.ensureAvailable() }
            }
        } else {
            Picker("Credentials", selection: $credentialID) {
                Text(sessionCredentialsTitle).tag(nil as UUID?)
                ForEach(vault.credentials) { Text($0.title).tag(Optional($0.id)) }
                if let credentialID, !vault.credentials.contains(where: { $0.id == credentialID }) { Text("Missing credential").tag(Optional(credentialID)) }
            }
            .onAppear { selectOnlyCredentialIfNeeded() }
            .onChange(of: vault.credentials.map(\.id)) { _, _ in selectOnlyCredentialIfNeeded() }
        }
    }

    private func selectOnlyCredentialIfNeeded() {
        guard autoSelectOnlyCredential, credentialID == nil, vault.credentials.count == 1 else { return }
        credentialID = vault.credentials[0].id
    }
}
