import SwiftUI
import AppKit

struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    private let buttonStore = SendStringButtonStore.shared
    @AppStorage("terminalTheme") private var globalTerminalTheme = TerminalColorScheme.mutyDark.rawValue
    @AppStorage("terminalFontSize") private var terminalFontSize = 13.0
    @AppStorage("terminalFontName") private var terminalFontName = ""
    let draft: ProfileDraft
    var onSave: ((SessionProfile) throws -> Bool)? = nil
    @ViewState private var profile: SessionProfile
    @ViewState private var port: String
    @ViewState private var page = "Connection"
    @ViewState private var error: String?

    init(model: AppModel, draft: ProfileDraft, onSave: ((SessionProfile) throws -> Bool)? = nil) {
        self.model = model; self.draft = draft
        self.onSave = onSave
        var initial = draft.profile
        if draft.original == nil && initial.folder == nil { initial.folder = model.selectedFolder }
        _profile = State(initialValue: initial)
        _port = State(initialValue: String(initial.port))
    }

    private func startingFolder(_ label: String, path: Binding<String?>) -> some View {
        HStack(spacing: SettingsStyle.columnSpacing) {
            SettingsFieldLabel(label)
            HStack {
                TextField(label + " starting folder", text: Binding(
                    get: { path.wrappedValue == "~" ? "~/" : path.wrappedValue ?? "~/" },
                    set: { path.wrappedValue = $0 }
                ), prompt: Text("~/"))
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.title = label + " starting folder"
                    panel.prompt = "Choose"
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    let value = (path.wrappedValue ?? "~/").trimmingCharacters(in: .whitespacesAndNewlines)
                    let expanded = (value as NSString).expandingTildeInPath
                    var isDirectory: ObjCBool = false
                    if expanded.hasPrefix("/"),
                       FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
                       isDirectory.boolValue {
                        panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
                    } else {
                        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                    }
                    panel.animationBehavior = .none
                    if panel.runModal() == .OK, let url = panel.url {
                        path.wrappedValue = url.path
                    }
                }
                .accessibilityLabel("Choose " + label.lowercased() + " starting folder")
            }
        }
    }

    private func selectDefaultKey() {
        if profile.authentication.supportsKey && profile.keyID == nil && profile.identityFile == nil {
            profile.keyID = model.keyLibrary.keys.first(where: { $0.pendingDeletion != true })?.id
        }
    }

    private var title: String {
        if draft.original == nil { return draft.fromTemporaryTab ? "Save as Session" : "New Session" }
        return (draft.fromTemporaryTab ? "Temporary Tab Settings — " : "Session Settings — ") + draft.profile.name
    }

    private var saveHint: String {
        if draft.original == nil {
            return draft.fromTemporaryTab ? "Creates a saved profile. The current tab remains temporary." :
                "Creates a saved profile in Session Manager."
        }
        return draft.fromTemporaryTab ? "Connection changes restart this tab. Appearance updates immediately." :
            "Connection changes apply on reconnect. Appearance updates immediately."
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
                GridRow {
                    SettingsFieldLabel("Protocol")
                    HStack(spacing: 16) {
                        Picker("Protocol", selection: $profile.connectionType) {
                            ForEach(ConnectionType.allCases) { Text($0.title).tag($0) }
                        }.labelsHidden()
                        if profile.connectionType == .ssh && !profile.tunnelOnly {
                            Toggle("SSH", isOn: $profile.sshEnabled)
                                .disabled(profile.sshEnabled && !profile.sftpEnabled)
                            Toggle("SFTP", isOn: $profile.sftpEnabled)
                                .disabled(profile.sftpEnabled && !profile.sshEnabled)
                        }
                    }.toggleStyle(.checkbox)
                }
                GridRow {
                    SettingsFieldLabel("Name")
                    HStack(spacing: 8) {
                        TextField("Name", text: $profile.name).accessibilityLabel("Name")
                        Button { profile.favorite.toggle() } label: {
                            Image(systemName: profile.favorite ? "star.fill" : "star")
                                .foregroundStyle(profile.favorite ? Color.yellow : Color.secondary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Favorite")
                        .accessibilityValue(profile.favorite ? "On" : "Off")
                        .help(profile.favorite ? "Remove from Favorites" : "Add to Favorites")
                    }
                }
                if profile.connectionType == .files { colorAndIconRow }
                if profile.connectionType.usesSSH {
                    GridRow {
                        SettingsFieldLabel("Host / IP")
                        HStack(spacing: 10) {
                            TextField("Host / IP", text: $profile.host)
                            Text("Port").foregroundStyle(.secondary)
                            TextField("Port", text: $port).frame(width: SettingsStyle.portWidth)
                        }
                    }
                    GridRow {
                        SettingsFieldLabel("Jump Host")
                        JumpHostPicker(selection: $profile.jumpHostID, model: model, excluding: profile.id)
                    }
                }
            }
            .settingsGroup()

            switch profile.connectionType {
            case .ssh:
                Text("Authentication").font(.headline)
                authenticationSettings
                x11Settings
            case .files:
                Text("Starting folders").font(.headline)
                VStack(alignment: .leading, spacing: 8) {
                    startingFolder("Left", path: $profile.filesLeftPath)
                    startingFolder("Right", path: $profile.filesRightPath)
                    Text("Used when a pane has no saved folder. ~/ opens your home folder.")
                        .font(.caption).foregroundStyle(.secondary)
                    SettingsSwitch("Show hidden files", isOn: Binding(get: { profile.filesShowHidden ?? true }, set: { profile.filesShowHidden = $0 }))
                }
                .settingsGroup()
            case .localShell:
                appearanceSettings
            }
        }
    }

    private var authenticationSettings: some View {
        Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
            GridRow {
                SettingsFieldLabel("Method")
                Picker("Method", selection: $profile.authentication) {
                    ForEach(AuthenticationMode.allCases) { Text($0.title).tag($0) }
                }.labelsHidden()
            }
            if profile.authentication.supportsKey && profile.authentication.supportsPassword {
                GridRow {
                    SettingsFieldLabel("SSH Key")
                    KeySelectionView(library: model.keyLibrary, keyID: $profile.keyID,
                                     legacyPath: $profile.identityFile).labelsHidden()
                }
            }
            if profile.authentication.supportsPassword {
                GridRow {
                    SettingsFieldLabel("Credentials")
                    CredentialSelectionView(vault: model.vault, credentialID: $profile.credentialID)
                        .labelsHidden()
                }
                if profile.credentialID != nil {
                    GridRow {
                        SettingsFieldLabel("Username")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                model.vault.credentials.first(where: { $0.id == profile.credentialID })?
                                    .username ?? profile.user)
                            Text("Provided by selected credential")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    GridRow {
                        SettingsFieldLabel("Username");
                        TextField("Username", text: $profile.user).accessibilityLabel("Username")
                    }
                }
                if profile.credentialID != nil || profile.savePassword {
                    GridRow {
                        SettingsFieldLabel("Password")
                        SavedPasswordView(
                            vault: model.vault, passwordID: profile.credentialID ?? profile.id
                        )
                        .id(profile.credentialID ?? profile.id)
                        .labelsHidden()
                    }
                }
                if profile.credentialID == nil {
                    if let original = draft.original, profile.savePassword {
                        GridRow {
                            Text("")
                            HStack {
                                ChangeSessionPasswordButton(model: model, profile: original)
                                    .disabled(!profile.sameDestination(as: original) || Int(port) != original.port)
                                Button("Forget Saved Password…") {
                                    if model.forgetSavedPassword(original) {
                                        profile.savePassword = false
                                    }
                                }.disabled(model.readOnly)
                            }
                        }
                    } else {
                        GridRow {
                            SettingsFieldLabel("Password"); Text("Ask when connecting")
                        }
                    }
                }
            }
            if profile.authentication.supportsKey && !profile.authentication.supportsPassword {
                GridRow {
                    SettingsFieldLabel("Username")
                    TextField("Username", text: $profile.user)
                }
                GridRow {
                    SettingsFieldLabel("SSH Key")
                    KeySelectionView(library: model.keyLibrary, keyID: $profile.keyID,
                                     legacyPath: $profile.identityFile).labelsHidden()
                }
            }
        }
        .settingsGroup()
    }

    private var x11Settings: some View {
        let available = profile.sshEnabled && !profile.tunnelOnly
        return SettingsSwitch("X11 forwarding (-Y)", isOn: Binding(
            get: { available && profile.x11Forwarding },
            set: { profile.x11Forwarding = $0 }
        ), hint: available ? "Grants remote applications trusted access to your local X11 server." :
            "Enable an SSH terminal to use X11 forwarding.")
            .disabled(!available)
            .settingsGroup()
    }

    private var colorAndIconRow: some View {
        GridRow {
            SettingsFieldLabel("Color")
            HStack(spacing: 8) {
                Picker(
                    "Session Color",
                    selection: Binding(get: { profile.color ?? "" }, set: { profile.color = $0.isEmpty ? nil : $0 })
                ) {
                    Text("Default").tag("")
                    ForEach(["Red", "Orange", "Yellow", "Green", "Blue", "Purple"], id: \.self) { Text($0).tag($0) }
                }.labelsHidden()
                Text("Icon").foregroundStyle(.secondary).padding(.leading, 12)
                Picker("Session Icon", selection: Binding(
                    get: { profile.icon ?? "" },
                    set: { profile.icon = $0.isEmpty ? nil : $0 }
                )) {
                    Label("Default", systemImage: profile.connectionType == .files ? "folder" : "desktopcomputer").tag("")
                    ForEach(SessionIcon.allCases) { icon in
                        Label { Text(icon.title) } icon: { CatalogIconView.image(icon.rawValue, fallback: "desktopcomputer") }.tag(icon.rawValue)
                    }
                }.labelsHidden()
            }
        }
    }

    private var appearanceSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
                    colorAndIconRow
                    GridRow {
                        SettingsFieldLabel("Button Bar")
                        Picker("Button Bar", selection: Binding(
                            get: { profile.buttonBarSet ?? "" },
                            set: { profile.buttonBarSet = $0 }
                        )) {
                            Text("General").tag("")
                            if let value = profile.buttonBarSet, !value.isEmpty,
                               !buttonStore.document.sets.contains(where: { $0.id.uuidString == value }) {
                                Text("Unavailable").tag(value)
                            }
                            ForEach(buttonStore.document.sets) { item in Text(item.name).tag(item.id.uuidString) }
                        }.labelsHidden()
                    }
                    GridRow {
                        SettingsFieldLabel("Terminal Theme")
                        Picker(
                            "Terminal Theme",
                            selection: Binding(
                                get: { profile.terminalTheme ?? "" }, set: { profile.terminalTheme = $0.isEmpty ? nil : $0 })
                        ) {
                            Text("Inherit from Settings").tag("")
                            ForEach(TerminalColorScheme.allCases) { Text($0.name).tag($0.rawValue) }
                        }.labelsHidden()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                TerminalThemePreview(
                    scheme: TerminalColorScheme.resolve(profile.terminalTheme ?? globalTerminalTheme),
                    fontName: terminalFontName,
                    pointSize: CGFloat(max(9, min(30, terminalFontSize)))
                )
            }
            .settingsGroup()
            if profile.connectionType.usesSSH {
                Text("Description").font(.headline)
                TextEditor(text: $profile.description)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 64)
                    .overlay(alignment: .topLeading) {
                        if profile.description.isEmpty {
                            Text("Add a description…").foregroundStyle(.secondary)
                                .padding(.horizontal, 5).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: SettingsStyle.cornerRadius))
                    .overlay(RoundedRectangle(cornerRadius: SettingsStyle.cornerRadius).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
                    .accessibilityLabel("Description")
            }
        }
    }

    var body: some View {
        let ssh = profile.connectionType.usesSSH
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle(title).lineLimit(1).truncationMode(.middle)
            if ssh {
                Picker("Session settings", selection: $page) {
                    Text("Connection").tag("Connection")
                    Text("Appearance").tag("Appearance")
                    Text("Port Forwarding").tag("Port Forwarding")
                }
                .labelsHidden().pickerStyle(.segmented)
                .fixedSize().frame(maxWidth: .infinity)
            }

            Group {
                if page == "Port Forwarding" && profile.connectionType.usesSSH {
                    ForwardingSettingsView(profile: $profile)
                } else {
                    ScrollView {
                        Group {
                            if ssh && page == "Appearance" { appearanceSettings }
                            else { connectionSettings }
                        }
                        .padding(4)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                    .persistentScrollIndicators(controlSize: .small)
                    .id(page)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                if let error {
                    Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
                        .lineLimit(3).help(error)
                } else {
                    Text(saveHint).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).fixedSize()
                Button("Save") {
                    do {
                        var updated = profile
                        if updated.connectionType.usesSSH {
                            guard let number = Int(port) else { page = "Connection"; throw MutyError("Enter a valid port.") }
                            updated.port = number
                        }
                        let changed = draft.original.map { !updated.sameDestination(as: $0) } ?? false
                        if !updated.authentication.supportsPassword || changed { updated.savePassword = false }
                        if !updated.authentication.supportsPassword { updated.credentialID = nil }
                        if !updated.authentication.supportsKey { updated.keyID = nil; updated.identityFile = nil }
                        if updated.connectionType.usesSSH, updated.authentication.supportsKey {
                            do { try model.validateSSHKeySelection(updated) }
                            catch { page = "Connection"; throw error }
                        }
                        if let onSave { guard try onSave(updated) else { return } }
                        else {
                            try model.save(updated, password: "", reuse: false)
                            if draft.fromTemporaryTab {
                                model.operationStatus = "Session saved. The current tab remains temporary."
                            }
                        }
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).fixedSize()
            }
        }
        .padding(SettingsStyle.pageInset)
        .frame(width: ssh ? 680 : 520, height: ssh ? 536 : 390)
        .onChange(of: profile.connectionType) { previous, current in
            page = "Connection"; error = nil
            if previous != .ssh && current == .ssh { profile.sshEnabled = true }
            if !previous.usesSSH || !current.usesSSH { profile.savePassword = false }
        }
        .onAppear { selectDefaultKey() }
        .onChange(of: profile.authentication) { _, _ in error = nil; selectDefaultKey() }
    }
}
