import SwiftUI
import AppKit

struct QuickConnectView: View {
    let dismiss: () -> Void
    let model: AppModel
    let presentingWindow: () -> NSWindow?
    @ViewState private var connectionType = ConnectionType.ssh
    @ViewState private var sshEnabled = true
    @ViewState private var sftpEnabled = false
    @ViewState private var x11Forwarding = false
    @ViewState private var host = ""
    @ViewState private var port = "22"
    @ViewState private var user = ""
    @ViewState private var error: String?
    @ViewState private var authentication = AuthenticationMode.password
    @ViewState private var credentialID: UUID?
    @ViewState private var keyID: UUID?
    @ViewState private var jumpHostID: UUID?
    @FocusState private var usernameFocused: Bool

    private var connectionHint: String {
        if connectionType.usesSSH, authentication.supportsPassword, credentialID == nil, !model.vault.isLocked {
            return "Select a saved credential to connect without entering a password, or leave it empty to enter one when prompted."
        }
        if connectionType.usesSSH, authentication.supportsPassword, credentialID == nil {
            return "Click Connect to enter the password when prompted. No target profile or password is saved."
        }
        return "No profile is saved."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            HStack {
                Image(systemName: "bolt.horizontal").font(.title2)
                SettingsPageTitle("Quick Connect")
            }
            Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
                GridRow {
                    SettingsFieldLabel("Protocol")
                    HStack(spacing: 16) {
                        Picker("Protocol", selection: $connectionType) {
                            ForEach(ConnectionType.allCases.filter { $0 != .files }) { Text($0.title).tag($0) }
                        }.dialogTabStop().labelsHidden()
                        if connectionType.usesSSH {
                            Toggle("SSH", isOn: $sshEnabled).dialogTabStop().disabled(sshEnabled && !sftpEnabled)
                            Toggle("SFTP", isOn: $sftpEnabled).dialogTabStop().disabled(sftpEnabled && !sshEnabled)
                        }
                    }.toggleStyle(.checkbox)
                }
                if connectionType.usesSSH {
                    GridRow {
                        SettingsFieldLabel("Host / IP")
                        HStack(spacing: 10) {
                            TextField("Host", text: $host).dialogTabStop()
                            Text("Port").foregroundStyle(.secondary)
                            TextField("Port", text: $port).dialogTabStop().frame(width: SettingsStyle.portWidth)
                        }
                    }
                    GridRow {
                        SettingsFieldLabel("Jump Host")
                        JumpHostPicker(selection: $jumpHostID, model: model)
                    }
                } else {
                    Text("Starts your default login shell in your home directory.").gridCellColumns(2)
                }
            }
            .settingsGroup()
            if connectionType.usesSSH {
                Text("Authentication").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
                    GridRow {
                        SettingsFieldLabel("Method")
                        Picker("Authentication", selection: $authentication) {
                            ForEach(AuthenticationMode.allCases) { Text($0.title).tag($0) }
                        }.dialogTabStop().labelsHidden()
                    }
                    GridRow {
                        SettingsFieldLabel("Username")
                        if authentication.supportsPassword, let credentialID {
                            Text(
                                model.vault.credentials.first(where: { $0.id == credentialID })?.username
                                    ?? "Unlock credentials to view")
                        } else {
                            TextField("Username", text: $user)
                                .dialogTabStop($usernameFocused)
                                .accessibilityLabel("Username")
                        }
                    }
                    if authentication.supportsKey {
                        GridRow {
                            SettingsFieldLabel("SSH Key")
                            KeySelectionView(
                                library: model.keyLibrary, keyID: $keyID,
                                presentingWindow: presentingWindow
                            )
                        }
                    }
                    if authentication.supportsPassword {
                        GridRow {
                            SettingsFieldLabel("Credentials")
                            CredentialSelectionView(
                                vault: model.vault, credentialID: $credentialID,
                                sessionCredentialsTitle: "Select a saved credential",
                                autoSelectOnlyCredential: true
                            )
                            .labelsHidden()
                        }
                    }
                }
                .settingsGroup()
                if sshEnabled {
                    SettingsSwitch("X11 forwarding (-Y)", isOn: $x11Forwarding,
                                   hint: "Grants remote applications trusted access to your local X11 server.")
                        .settingsGroup()
                }
            }
            Text(connectionHint)
                .font(.caption).foregroundStyle(.secondary)
            if let error { IssueLabel(error).font(.callout).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.dialogTabStop().keyboardShortcut(.cancelAction)
                Button("Connect") {
                    do {
                        if connectionType.usesSSH {
                            var profile = SessionProfile()
                            profile.connectionType = connectionType
                            profile.sshEnabled = sshEnabled; profile.sftpEnabled = sftpEnabled
                            guard let number = Int(port) else { throw MutyError("Enter a valid port.") }
                            let selectedUser: String
                            if authentication.supportsPassword, let credentialID {
                                try model.vault.ensureAvailable()
                                selectedUser = try model.vault.credential(credentialID).username
                            } else { selectedUser = user }
                            let address = try ConnectionAddress.parse(host, defaultUser: selectedUser, defaultPort: number)
                            if authentication.supportsPassword, credentialID != nil, address.user != selectedUser {
                                throw MutyError("The username in Host does not match the selected credential (\(selectedUser)).")
                            }
                            profile.host = address.host; profile.port = address.port; profile.user = address.user
                            if let jumpHostID {
                                guard model.profiles.contains(where: {
                                    $0.id == jumpHostID && $0.connectionType == .ssh && $0.jumpHostID == nil
                                }) else { throw MutyError("Jump host is unavailable. Select another session.") }
                                profile.jumpHostID = jumpHostID
                            }
                            profile.authentication = authentication
                            profile.x11Forwarding = sshEnabled && x11Forwarding
                            profile.credentialID = authentication.supportsPassword ? credentialID : nil
                            profile.keyID = authentication.supportsKey ? keyID : nil
                            if authentication.supportsKey {
                                try model.validateSSHKeySelection(profile)
                            }
                            model.connect(try profile.validated(), temporary: true)
                        } else {
                            model.openLocalShell()
                        }
                        dismiss()
                    } catch SessionProfile.ValidationError.missingUsername {
                        self.error = SessionProfile.ValidationError.missingUsername.localizedDescription
                        usernameFocused = true
                    } catch { self.error = error.localizedDescription }
                }.dialogTabStop().keyboardShortcut(.defaultAction)
            }
        }.padding(SettingsStyle.pageInset).frame(minWidth: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { selectDefaultKey() }
        .onChange(of: authentication) { _, _ in selectDefaultKey() }
    }

    private func selectDefaultKey() {
        if authentication.supportsKey && keyID == nil {
            keyID = model.keyLibrary.keys.first(where: { $0.available })?.id
        }
    }


}
