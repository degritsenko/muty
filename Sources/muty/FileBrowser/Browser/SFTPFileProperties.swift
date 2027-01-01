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
    @ViewState private var applying = false
    @ViewState private var applyError: String?
    private var mode: UInt32? {
        guard (1...4).contains(permissions.count), permissions.allSatisfy({ ("0"..."7").contains($0) }) else { return nil }
        return UInt32(permissions, radix: 8)
    }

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
                                permissionRow("Owner", mask: 0o400)
                                permissionRow("Group", mask: 0o040)
                                permissionRow("Other", mask: 0o004)
                            }
                            Divider()
                            HStack(spacing: 12) {
                                propertyLabel("Octal mode")
                                TextField("Octal mode", text: $permissions).dialogTabStop()
                                    .labelsHidden().fontDesign(.monospaced).frame(width: 68)
                                    .onChange(of: permissions) { applyError = nil }
                            }
                            if mode == nil && !permissions.isEmpty {
                                IssueLabel("Use up to four octal digits, for example 0644.", isFailure: false).font(.caption)
                            } else if attributes.permissions == nil {
                                Text("Permissions unavailable; enter an octal mode to edit.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 12) {
                                propertyLabel("Special bits")
                                permissionToggle("Set UID", 0o4000)
                                permissionToggle("Set GID", 0o2000)
                                permissionToggle("Sticky", 0o1000)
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
            if let applyError {
                IssueLabel(applyError).font(.caption).textSelection(.enabled)
            }
            HStack {
                Spacer()
                if file.isSymlink {
                    Button("Close") { dismiss() }.dialogTabStop().keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) {
                        if applying { browser.cancelPermissionChange(remote: remote) } else { dismiss() }
                    }.dialogTabStop().keyboardShortcut(.cancelAction)
                        .disabled(applying && !browser.canCancelOperation)
                    Button(applying ? "Applying…" : "Apply") {
                        guard let mode else { return }
                        applying = true
                        applyError = nil
                        browser.changePermissions(file, permissions: mode, remote: remote, directory: directory) { result in
                            applying = false
                            switch result {
                            case .success: dismiss()
                            case .failure(let error):
                                if !(error is CancellationError) { applyError = error.localizedDescription }
                            }
                        }
                    }.dialogTabStop().disabled(applying || browser.busy || browser.disconnected || mode == nil)
                }
            }
        }
        .interactiveDismissDisabled(applying)
        .onAppear { permissions = attributes.permissions.map { String(format: "%04o", $0 & 0o7777) } ?? "" }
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

    private func permissionRow(_ title: String, mask: UInt32) -> some View {
        GridRow {
            propertyLabel(title)
            permissionToggle("\(title) Read", mask)
            permissionToggle("\(title) Write", mask >> 1)
            permissionToggle("\(title) Execute", mask >> 2)
        }.labelsHidden()
    }

    private func permissionToggle(_ title: String, _ bit: UInt32) -> some View {
        Toggle(title, isOn: Binding(
            get: { (mode ?? 0) & bit != 0 },
            set: { enabled in
                guard let mode else { return }
                permissions = String(format: "%04o", enabled ? mode | bit : mode & ~bit)
            }
        )).dialogTabStop().disabled(mode == nil)
    }
}
