import SwiftUI
import AppKit

struct ProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: AppModel
    @ObservedObject private var buttonStore = SendStringButtonStore.shared
    @AppStorage("terminalTheme") private var globalTerminalTheme = TerminalColorScheme.mutyDark.rawValue
    @AppStorage("terminalFontSize") private var terminalFontSize = 13.0
    @AppStorage("terminalFontName") private var terminalFontName = ""
    let draft: ProfileDraft
    var onSave: ((SessionProfile) throws -> Bool)? = nil
    @ViewState private var profile: SessionProfile
    @ViewState private var port: String
    @ViewState private var page = "General"
    @ViewState private var error: String?

    init(model: AppModel, draft: ProfileDraft, onSave: ((SessionProfile) throws -> Bool)? = nil) {
        self.model = model; self.draft = draft
        self.onSave = onSave
        var initial = draft.profile
        if initial.authentication == .agent || initial.authentication == .automatic {
            initial.authentication = (initial.keyID != nil || !(initial.identityFile ?? "").isEmpty) ? .identityFile : .password
        }
        if draft.original == nil && initial.folder == nil { initial.folder = model.selectedFolder }
        _profile = State(initialValue: initial)
        _port = State(initialValue: String(initial.port))
    }

    private func startingFolder(_ label: String, path: Binding<String?>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(label, text: Binding(
                    get: { path.wrappedValue == "~" ? "~/" : path.wrappedValue ?? "~/" },
                    set: { path.wrappedValue = $0 }
                ), prompt: Text("~/"))
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.title = label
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
                .accessibilityLabel("Choose " + label.lowercased())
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
        return (draft.fromTemporaryTab ? "Temporary Tab Settings — " : "Saved Session Settings — ") + draft.profile.name
    }

    private var saveHint: String {
        if draft.original == nil {
            return draft.fromTemporaryTab ? "Creates a saved profile. The current tab remains temporary." :
                "Creates a saved profile in Session Manager."
        }
        return draft.fromTemporaryTab ? "Applies to this temporary tab. Connection changes restart it; appearance and Button Bar apply immediately." :
            "Saves the session. Connection changes apply on reconnect; appearance and Button Bar apply immediately."
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary)
            .frame(width: 110, alignment: .leading)
    }

    private var generalSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Session").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                    GridRow {
                        fieldLabel("Protocol")
                        Picker("Protocol", selection: $profile.connectionType) {
                            ForEach(ConnectionType.allCases) { Text($0.title).tag($0) }
                        }.labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Name");
                        TextField("Name", text: $profile.name).accessibilityLabel("Name")
                    }
                    GridRow {
                        Text(""); Toggle("Favorite", isOn: $profile.favorite)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if profile.connectionType == .ssh && !profile.tunnelOnly {
                    HStack(spacing: 20) {
                        Text("Open:")
                        Toggle("SSH", isOn: $profile.sshEnabled).disabled(profile.sshEnabled && !profile.sftpEnabled)
                        Toggle("SFTP", isOn: $profile.sftpEnabled).disabled(profile.sftpEnabled && !profile.sshEnabled)
                        Spacer()
                    }.toggleStyle(.checkbox).controlSize(.regular)
                }
                if profile.connectionType == .localShell {
                    Text("Starts your default login shell in your home directory.").font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text("Appearance").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                    GridRow {
                        fieldLabel("Session Color")
                        Picker(
                            "Session Color",
                            selection: Binding(get: { profile.color ?? "" }, set: { profile.color = $0.isEmpty ? nil : $0 })
                        ) {
                            Text("Default").tag("")
                            ForEach(["Red", "Orange", "Yellow", "Green", "Blue", "Purple"], id: \.self) { Text($0).tag($0) }
                        }.labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Session Icon")
                        Picker("Session Icon", selection: Binding(
                            get: { profile.icon ?? "" },
                            set: { profile.icon = $0.isEmpty ? nil : $0 }
                        )) {
                            Label("Default", systemImage: "desktopcomputer").tag("")
                            ForEach(SessionIcon.allCases) { icon in
                                Label { Text(icon.title) } icon: { CatalogIconView.image(icon.rawValue, fallback: "desktopcomputer") }.tag(icon.rawValue)
                            }
                        }.labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Button Bar")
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
                        fieldLabel("Terminal Theme")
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
                Text(profile.terminalTheme == nil ? "Inherited from Settings" : "Session override")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if profile.connectionType == .files {
                    Divider()
                    Text("Starting folders").font(.headline)
                    startingFolder("Left starting folder", path: $profile.filesLeftPath)
                    startingFolder("Right starting folder", path: $profile.filesRightPath)
                    Text("~/ is your home folder. These paths are used when no folder has been saved for the pane.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Show hidden files", isOn: Binding(get: { profile.filesShowHidden ?? true }, set: { profile.filesShowHidden = $0 }))
                        .toggleStyle(.checkbox)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Description").font(.headline)
                    TextEditor(text: $profile.description)
                        .font(.body)
                        .persistentScrollIndicators()
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor))
                        .overlay(Rectangle().stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
                        .accessibilityLabel("Description")
                }.frame(height: 70)

            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        .persistentScrollIndicators()
    }

    var body: some View {
        let savedType = draft.fromTemporaryTab ? nil : draft.original?.connectionType
        let additionalHeight: CGFloat = switch savedType {
        case .ssh: 110
        case .localShell: 50
        default: 0
        }
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.bold())
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(profile.connectionType == .ssh ? ["General", "SSH", "Port Forwarding"] : ["General"], id: \.self) { item in
                        Button { page = item } label: {
                            Text(item).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                .background(page == item ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                }.frame(width: 145)
                Divider()
                if page == "Port Forwarding" && profile.connectionType == .ssh {
                    ForwardingSettingsView(profile: $profile)
                } else {
                    if page == "General" || !profile.connectionType.usesSSH {
                        generalSettings
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Connection").font(.headline)
                                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                                    GridRow {
                                        fieldLabel("Host / IP");
                                        TextField("Host / IP", text: $profile.host).accessibilityLabel("Host / IP")
                                    }
                                    GridRow {
                                        fieldLabel("Port");
                                        HStack {
                                            TextField("Port", text: $port).accessibilityLabel("Port").frame(width: 84)
                                            Spacer(minLength: 0)
                                        }
                                    }
                                    GridRow {
                                        fieldLabel("Jump Host");
                                        JumpHostPicker(selection: $profile.jumpHostID, model: model, excluding: profile.id)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Text("Authentication").font(.headline)
                                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                                    GridRow {
                                        fieldLabel("Method")
                                        Picker("Method", selection: $profile.authentication) {
                                            ForEach(AuthenticationMode.selectable) { Text($0.title).tag($0) }
                                        }.labelsHidden()
                                    }
                                    if profile.authentication.supportsKey && profile.authentication.supportsPassword {
                                        GridRow {
                                            fieldLabel("SSH Key")
                                            KeySelectionView(library: model.keyLibrary, keyID: $profile.keyID,
                                                             legacyPath: $profile.identityFile).labelsHidden()
                                        }
                                    }
                                    if profile.authentication.supportsPassword {
                                        GridRow {
                                            fieldLabel("Credentials")
                                            CredentialSelectionView(vault: model.vault, credentialID: $profile.credentialID)
                                                .labelsHidden()
                                        }
                                        if profile.credentialID != nil {
                                            GridRow {
                                                fieldLabel("Username")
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
                                                fieldLabel("Username");
                                                TextField("Username", text: $profile.user).accessibilityLabel("Username")
                                            }
                                        }
                                        if profile.credentialID != nil || profile.savePassword {
                                            GridRow {
                                                fieldLabel("Password")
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
                                                    Text("");
                                                    HStack {
                                                        Button("Forget Saved Password…") {
                                                            if model.forgetSavedPassword(original) {
                                                                profile.savePassword = false
                                                            }
                                                        }.disabled(model.readOnly)
                                                    }
                                                }
                                            } else {
                                                GridRow {
                                                    fieldLabel("Password"); Text("Ask when connecting")
                                                }
                                            }
                                        }
                                    }
                                    if profile.authentication.supportsKey {
                                        if !profile.authentication.supportsPassword {
                                        GridRow {
                                            fieldLabel("Username");
                                            TextField("Username", text: $profile.user).accessibilityLabel("Username")
                                        }
                                        }
                                        if !profile.authentication.supportsPassword {
                                        GridRow {
                                            fieldLabel("SSH Key");
                                            KeySelectionView(
                                                library: model.keyLibrary, keyID: $profile.keyID,
                                                legacyPath: $profile.identityFile
                                            ).labelsHidden()
                                        }
                                        }
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Divider().padding(.vertical, 4)
                                Toggle("Enable X11 forwarding (-Y)", isOn: Binding(
                                    get: { profile.sshEnabled && !profile.tunnelOnly && profile.x11Forwarding },
                                    set: { profile.x11Forwarding = $0 }
                                ))
                                    .disabled(!profile.sshEnabled || profile.tunnelOnly)
                                if !profile.sshEnabled || profile.tunnelOnly {
                                    Text("Enable an SSH terminal to use X11 forwarding.").font(.caption).foregroundStyle(.secondary)
                                }
                                Text("Requires a running X11 server. Remote applications receive trusted access to your X server.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .topLeading).padding(.vertical, 4)
                        }
                        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                        .persistentScrollIndicators()
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            if let error { Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
            Text(saveHint).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).fixedSize()
                Button("Save") {
                    do {
                        var updated = profile
                        if updated.connectionType.usesSSH {
                            guard let number = Int(port) else { page = "SSH"; throw MutyError("Enter a valid port.") }
                            updated.port = number
                        }
                        let changed = draft.original.map { !updated.sameDestination(as: $0) } ?? false
                        if !updated.authentication.supportsPassword || changed { updated.savePassword = false }
                        if !updated.authentication.supportsPassword { updated.credentialID = nil }
                        if !updated.authentication.supportsKey { updated.keyID = nil; updated.identityFile = nil }
                        if updated.connectionType.usesSSH, updated.authentication.supportsKey {
                            do { try model.validateSSHKeySelection(updated) }
                            catch { page = "SSH"; throw error }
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
        }.padding(22).frame(minWidth: 760, idealWidth: 820,
                            minHeight: 440 + additionalHeight,
                            idealHeight: 530 + additionalHeight)
        .onChange(of: profile.connectionType) { previous, current in
            page = "General"; error = nil
            if previous != .ssh && current == .ssh { profile.sshEnabled = true }
            if !previous.usesSSH || !current.usesSSH { profile.savePassword = false }
        }
        .onAppear { selectDefaultKey() }
        .onChange(of: profile.authentication) { _, _ in error = nil; selectDefaultKey() }
    }
}
