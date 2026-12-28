import SwiftUI

struct FilePropertiesSnapshot: Identifiable {
    var id: String { file.id }
    let directory: BrowserDirectory
    let file: BrowserFile
    let attributes: SFTPAttributes
    let target: String?
}

struct SFTPFileProperties: View {
    let browser: SFTPBrowserModel
    let remote: Bool
    let directory: BrowserDirectory
    let file: BrowserFile
    let attributes: SFTPAttributes
    let target: String?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var permissions = "0644"
    @ViewState private var ownerRead = false
    @ViewState private var ownerWrite = false
    @ViewState private var ownerExecute = false
    @ViewState private var groupRead = false
    @ViewState private var groupWrite = false
    @ViewState private var groupExecute = false
    @ViewState private var otherRead = false
    @ViewState private var otherWrite = false
    @ViewState private var otherExecute = false
    @ViewState private var setUID = false
    @ViewState private var setGID = false
    @ViewState private var sticky = false

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Properties")
            ScrollView {
                VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                    Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                        propertyRow("Name", file.name)
                        propertyRow("Location", directory.logicalPath)
                        if directory.hasAlias { propertyRow("Resolved", directory.canonicalPath) }
                        propertyRow("Type", file.isSymlink ? "Symbolic Link" : file.isDirectory ? "Folder" : "File")
                        if file.isSymlink { propertyRow("Target", target ?? "Unavailable") }
                        propertyRow("Size", attributes.size.map { SFTPBrowserView.bytes($0) } ?? "Unavailable")
                        propertyRow("Modified", attributes.modified?.formatted(date: .long, time: .standard) ?? "Unavailable")
                        propertyRow("Owner", file.ownerName ?? attributes.owner.map(String.init) ?? "Unavailable")
                        propertyRow("Group", file.groupName ?? attributes.group.map(String.init) ?? "Unavailable")
                        if file.isSymlink {
                            propertyRow("Permissions", attributes.permissions.map { String(format: "%04o", $0 & 0o7777) } ?? "Unavailable")
                        }
                    }
                    .settingsGroup()

                    if !file.isSymlink {
                        Text("Permissions").font(.headline)
                        SettingsSection {
                            Grid(horizontalSpacing: 12, verticalSpacing: 7) {
                                GridRow {
                                    propertyLabel("")
                                    ForEach(["Read", "Write", "Execute"], id: \.self) { title in
                                        Text(title).font(.caption).foregroundStyle(.secondary)
                                            .frame(maxWidth: .infinity)
                                    }
                                }
                                permissionRow("Owner", read: $ownerRead, write: $ownerWrite, execute: $ownerExecute)
                                permissionRow("Group", read: $groupRead, write: $groupWrite, execute: $groupExecute)
                                permissionRow("Other", read: $otherRead, write: $otherWrite, execute: $otherExecute)
                            }
                            Divider()
                            HStack(spacing: 12) {
                                propertyLabel("Octal mode")
                                TextField("Octal mode", text: $permissions)
                                    .labelsHidden().fontDesign(.monospaced).frame(width: 68)
                                    .onChange(of: permissions) { _, value in updatePermissionToggles(value) }
                            }
                            if attributes.permissions == nil {
                                Text("Permissions unavailable; enter an octal mode to edit.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 12) {
                                propertyLabel("Special bits")
                                Toggle("Set UID", isOn: $setUID).onChange(of: setUID) { _, _ in updateOctal() }
                                Toggle("Set GID", isOn: $setGID).onChange(of: setGID) { _, _ in updateOctal() }
                                Toggle("Sticky", isOn: $sticky).onChange(of: sticky) { _, _ in updateOctal() }
                            }
                        }
                    }
                }.padding(4)
            }
            .disabled(browser.busy || browser.disconnected)
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .toggleStyle(.checkbox)
            if remote && !browser.localOnly && !file.isSymlink {
                Text("Owner and group are read-only on this SFTP connection.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                if file.isSymlink {
                    Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Apply") {
                        browser.changePermissions(file, mode: permissions, remote: remote, directory: directory)
                        dismiss()
                    }.disabled(browser.busy || browser.disconnected || UInt32(permissions, radix: 8).map { $0 <= 0o7777 } != true)
                }
            }
        }
        .onAppear {
            if let mode = attributes.permissions { applyPermissionBits(mode) }
            else { permissions = "" }
        }
        .padding(SettingsStyle.pageInset).frame(width: 480, height: file.isSymlink ? 354 : (remote && !browser.localOnly ? 556 : 530))
    }

    private func propertyLabel(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary).frame(width: 86, alignment: .leading)
    }

    private func propertyRow(_ title: String, _ value: String) -> some View {
        GridRow {
            propertyLabel(title)
            Text(verbatim: value).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func permissionRow(_ title: String, read: Binding<Bool>, write: Binding<Bool>, execute: Binding<Bool>) -> some View {
        GridRow {
            propertyLabel(title)
            Toggle("\(title) Read", isOn: read).onChange(of: read.wrappedValue) { _, _ in updateOctal() }
            Toggle("\(title) Write", isOn: write).onChange(of: write.wrappedValue) { _, _ in updateOctal() }
            Toggle("\(title) Execute", isOn: execute).onChange(of: execute.wrappedValue) { _, _ in updateOctal() }
        }
        .labelsHidden()
    }

    private func applyPermissionBits(_ mode: UInt32) {
        ownerRead = mode & 0o400 != 0; ownerWrite = mode & 0o200 != 0; ownerExecute = mode & 0o100 != 0
        groupRead = mode & 0o040 != 0; groupWrite = mode & 0o020 != 0; groupExecute = mode & 0o010 != 0
        otherRead = mode & 0o004 != 0; otherWrite = mode & 0o002 != 0; otherExecute = mode & 0o001 != 0
        setUID = mode & 0o4000 != 0; setGID = mode & 0o2000 != 0; sticky = mode & 0o1000 != 0
        permissions = String(format: "%04o", mode & 0o7777)
    }

    private func updatePermissionToggles(_ value: String) {
        guard let mode = UInt32(value, radix: 8), mode <= 0o7777 else { return }
        applyPermissionBits(mode)
    }

    private func updateOctal() {
        guard UInt32(permissions, radix: 8).map({ $0 <= 0o7777 }) == true else { return }
        var mode: UInt32 = 0
        if ownerRead { mode |= 0o400 }; if ownerWrite { mode |= 0o200 }; if ownerExecute { mode |= 0o100 }
        if groupRead { mode |= 0o040 }; if groupWrite { mode |= 0o020 }; if groupExecute { mode |= 0o010 }
        if otherRead { mode |= 0o004 }; if otherWrite { mode |= 0o002 }; if otherExecute { mode |= 0o001 }
        if setUID { mode |= 0o4000 }; if setGID { mode |= 0o2000 }; if sticky { mode |= 0o1000 }
        permissions = String(format: "%04o", mode)
    }
}
