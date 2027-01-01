import SwiftUI

struct BulkEditRequest: Identifiable {
    let id = UUID()
    let folder: String?
    let profiles: [SessionProfile]
    var includesSubfolders = true
}

struct BulkSessionEditor: View {
    let model: AppModel
    private let buttonStore = SendStringButtonStore.shared
    let request: BulkEditRequest
    @Environment(\.dismiss) private var dismiss
    @ViewState private var changeColor = false
    @ViewState private var color = ""
    @ViewState private var changeIcon = false
    @ViewState private var sessionIcon = "mixed"
    @ViewState private var changeTheme = false
    @ViewState private var terminalTheme = ""
    @ViewState private var changeButtonBar = false
    @ViewState private var buttonBarSet: String? = "mixed"
    @ViewState private var changeModes = false
    @ViewState private var sshEnabled = true
    @ViewState private var sftpEnabled = true
    @ViewState private var changeUser = false
    @ViewState private var user = ""
    @ViewState private var changeKey = false
    @ViewState private var key = ""
    @ViewState private var assignCredential = false
    @ViewState private var credentialID: UUID?
    @ViewState private var changeJump = false
    @ViewState private var jump = ""
    @ViewState private var error: String?

    private var sshProfiles: [SessionProfile] { request.profiles.filter { $0.connectionType.usesSSH } }
    private var sharedLinks: Int { sshProfiles.filter { $0.credentialID != nil }.count }
    private var hasSSH: Bool { request.profiles.contains { $0.connectionType.usesSSH } }

    private var enabled: Bool {
        !request.profiles.isEmpty && ((hasSSH && (changeModes || changeUser || changeKey || changeJump || assignCredential)) || changeColor || changeTheme || changeButtonBar || changeIcon)
        && (!changeIcon || sessionIcon != "mixed")
        && (!changeButtonBar || buttonBarSet != "mixed")
        && (!hasSSH || !changeUser || !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        && (!hasSSH || !changeKey || UUID(uuidString: key) != nil)
        && (!hasSSH || !assignCredential || (credentialID != nil && !changeKey && !changeUser))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Bulk Edit Sessions")
            Text("\(request.folder ?? "Sessions") · \(request.profiles.count) sessions\(request.includesSubfolders ? ", including subfolders" : "")")
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
                Text("Appearance").font(.headline).gridCellColumns(2)
                GridRow {
                    Toggle("Session Color", isOn: $changeColor).dialogTabStop()
                        Picker("Session Color", selection: $color) {
                            Text("Default").tag("")
                            ForEach(["Red", "Orange", "Yellow", "Green", "Blue", "Purple"], id: \.self) { Text($0).tag($0) }
                        }.dialogTabStop().labelsHidden().disabled(!changeColor)
                }
                GridRow {
                    Toggle("Change Icon", isOn: $changeIcon).dialogTabStop()
                    Picker("Session Icon", selection: $sessionIcon) {
                        Label("Default", systemImage: "desktopcomputer").tag("")
                        if sessionIcon == "mixed" { Label("Multiple values", systemImage: "square.stack.3d.up").tag("mixed") }
                        ForEach(SessionIcon.allCases) { icon in
                            Label { Text(icon.title) } icon: {
                                CatalogIconView.image(icon.rawValue, fallback: "desktopcomputer")
                            }.tag(icon.rawValue)
                        }
                    }.dialogTabStop().labelsHidden().disabled(!changeIcon)
                }
                GridRow {
                    Toggle("Terminal Theme", isOn: $changeTheme).dialogTabStop()
                        Picker("Terminal Theme", selection: $terminalTheme) {
                            Text("Inherit from Settings").tag("")
                            ForEach(TerminalColorScheme.allCases) { Text($0.name).tag($0.rawValue) }
                        }.dialogTabStop().labelsHidden().disabled(!changeTheme)
                }
                GridRow {
                    Toggle("Button Bar", isOn: $changeButtonBar).dialogTabStop()
                    Picker("Button Bar", selection: $buttonBarSet) {
                        if buttonBarSet == "mixed" { Text("Multiple values").tag(Optional("mixed")) }
                        Text(buttonStore.document.automaticLabel).tag(String?.none)
                        Text(ButtonBarSet.builtInName).tag(Optional(""))
                        ForEach(buttonStore.document.sets) { item in
                            Text(item.name).tag(Optional(item.id.uuidString))
                        }
                    }.dialogTabStop().labelsHidden().disabled(!changeButtonBar)
                }
                Divider().gridCellColumns(2)
                Text("Connection").font(.headline).gridCellColumns(2)
                GridRow {
                    Toggle("SSH / SFTP", isOn: $changeModes).dialogTabStop().disabled(!hasSSH)
                        HStack(spacing: 20) {
                            Toggle("SSH", isOn: $sshEnabled).dialogTabStop().disabled(sshEnabled && !sftpEnabled)
                            Toggle("SFTP", isOn: $sftpEnabled).dialogTabStop().disabled(sftpEnabled && !sshEnabled)
                        }.disabled(!hasSSH || !changeModes)
                }
                GridRow {
                    Toggle("Username", isOn: $changeUser).dialogTabStop().disabled(!hasSSH)
                    TextField("Username", text: $user).dialogTabStop().textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Username").disabled(!hasSSH || !changeUser)
                }
                GridRow {
                    Toggle("SSH Key", isOn: $changeKey).dialogTabStop().disabled(!hasSSH)
                        Picker("SSH Key", selection: $key) {
                            Text("Select a key").tag("")
                            ForEach(model.keyLibrary.keys.filter { $0.available }) { item in
                                Text(item.name).tag(item.id.uuidString)
                            }
                        }.dialogTabStop().labelsHidden().disabled(!hasSSH || !changeKey)
                }
                GridRow {
                    Toggle("Shared Credential", isOn: $assignCredential).dialogTabStop().disabled(!hasSSH)
                        CredentialSelectionView(vault: model.vault, credentialID: $credentialID)
                            .labelsHidden().disabled(!hasSSH || !assignCredential)
                }
                GridRow {
                    Toggle("Jump Host", isOn: $changeJump).dialogTabStop().disabled(!hasSSH)
                        Picker("Jump Host", selection: $jump) {
                            Text("None (direct connection)").tag("")
                            ForEach(model.profiles.filter { item in
                                item.connectionType == .ssh && item.jumpHostID == nil && !request.profiles.contains(where: { $0.id == item.id })
                            }) { item in Text(item.name).tag(item.id.uuidString) }
                        }.dialogTabStop().labelsHidden().disabled(!hasSSH || !changeJump)
                }
            }
            .toggleStyle(.checkbox)
            .settingsGroup()
            Text("Only checked fields change. Appearance applies to all selected sessions. Connection fields apply to SSH and SFTP sessions. Terminal themes apply immediately. Connection settings apply on reconnect.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { IssueLabel(error).textSelection(.enabled) }
            HStack {
                Button("Forget saved passwords…", role: .destructive) { ModalPresentation.schedule { confirmForget() } }.dialogTabStop()
                    .disabled(!hasSSH || model.readOnly)
                Spacer()
                Button("Cancel") { dismiss() }.dialogTabStop().keyboardShortcut(.cancelAction)
                Button("Apply…") { ModalPresentation.schedule { confirmApply() } }.dialogTabStop().disabled(!enabled).keyboardShortcut(.defaultAction)
            }
        }.padding(SettingsStyle.pageInset).frame(width: 660)
        .onAppear {
            let icons = Set(request.profiles.map { $0.icon ?? "" })
            sessionIcon = icons.count == 1 ? icons.first! : "mixed"
            let values = Set(request.profiles.map(\.buttonBarSet))
            buttonBarSet = values.count == 1 ? values.first! : "mixed"
        }
    }

    private func confirmForget() {
        let panel = ConfirmationPanel(title: "Forget passwords for \(sshProfiles.count) SSH/SFTP sessions?",
                                      text: "Delete saved session passwords, disable password saving and unlink \(sharedLinks) shared credential bindings. Shared credentials stay in the vault. Pending authentication is cancelled. Established SSH connections stay open. Other edits in this form are applied separately.",
                                      buttons: ["Forget saved passwords", "Cancel"], defaultIndex: 1, cancelIndex: 1)
        guard panel.run() == .alertFirstButtonReturn else { return }
        do {
            try model.forgetBulkSavedPasswords(request)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func confirmApply() {
        let panel = ConfirmationPanel(title: "Apply changes to \(request.profiles.count) sessions?",
                                      buttons: ["Apply to All \(request.profiles.count) Sessions", "Cancel"], defaultIndex: 1, cancelIndex: 1)
        guard panel.run() == .alertFirstButtonReturn else { return }
        do {
            try model.applyBulkEdit(request, user: hasSSH && changeUser ? user : nil,
                keyID: hasSSH && changeKey ? UUID(uuidString: key) : nil,
                changeJump: hasSSH && changeJump, jumpID: UUID(uuidString: jump), credentialID: hasSSH && assignCredential ? credentialID : nil,
                sshEnabled: hasSSH && changeModes ? sshEnabled : nil, sftpEnabled: hasSSH && changeModes ? sftpEnabled : nil,
                changeColor: changeColor, color: color.isEmpty ? nil : color,
                changeTheme: changeTheme, terminalTheme: terminalTheme.isEmpty ? nil : terminalTheme,
                changeButtonBar: changeButtonBar, buttonBarSet: buttonBarSet,
                changeIcon: changeIcon, icon: sessionIcon.isEmpty ? nil : sessionIcon)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
