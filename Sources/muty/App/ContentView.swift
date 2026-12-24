import SwiftUI
import AppKit
import UniformTypeIdentifiers
import struct SwiftTerm.SearchOptions

struct ContentView: View {
    @Bindable var model: AppModel
    let showingSettings: Bool
    @ViewState private var search = ""
    @ViewState private var sessionManagerVisible = UserDefaults.standard.bool(forKey: "sessionManagerPinned")
    @AppStorage(AppModel.manualOrderKey) private var manualOrder = false
    @AppStorage("sessionManagerPinned") private var sessionManagerPinned = false
    @ViewState private var outsideDismissEvent: Int?
    @ViewState private var dismissedByOutsideClick = false
    @ViewState private var sessionSearchFocused = false
    @ViewState private var pasteNotice: (id: UUID, message: String)?
    @ViewState private var selectedRows: Set<SessionRowID> = []
    @ViewState private var lastSessionRow: SessionRowID?
    @ViewState private var expandedFolders: Set<String> = []
    @FocusState private var managerListFocused: Bool
    @ViewState private var favoritesExpanded = true
    @ViewState private var sessionsExpanded = true
    @ViewState private var rootDropTarget = false
    @ViewState private var folderName = ""
    @ViewState private var renameFolder: String?
    @ViewState private var renameValue = ""
    @ViewState private var showFolderPrompt = false
    @ViewState private var showRenamePrompt = false
    @GestureState private var managerDrag: CGFloat = 0
    @AppStorage("sessionManagerWidth") private var managerWidth = 280.0
    @AppStorage("sessionManagerFontSize") private var managerFontSize = 12
    @AppStorage("showButtonBar") private var showButtonBar = false
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @AppStorage("terminalScrollback") private var scrollback = 10000.0
    @AppStorage("optionAsMetaKey") private var optionAsMetaKey = true
    @AppStorage("terminalTheme") private var theme = TerminalColorScheme.mutyDark.rawValue
    @AppStorage("terminalFontName") private var fontName = ""

    private var filtered: [SessionProfile] {
        model.profiles.filter { profile in
            let matchesFolder: Bool
            if model.selectedFolder == "__favorites" { matchesFolder = profile.favorite }
            else { matchesFolder = profile.folder == model.selectedFolder }
            return matchesFolder && (search.isEmpty ||
                "\(profile.name) \(profile.endpoint)".localizedCaseInsensitiveContains(search))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }


    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Button { toggleSessionManager() } label: {
                    Text("Session Manager").font(.system(size: 12))
                        .fixedSize().rotationEffect(.degrees(-90))
                        .frame(width: 26, height: 130)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .background(sessionManagerVisible ? Color.accentColor.opacity(0.2) : Color.clear)
                    .accessibilityLabel("Session Manager")
                    .accessibilityValue(sessionManagerVisible ? "Expanded" : "Collapsed")
                    .help("Toggle Session Manager")
                Spacer(minLength: 0)
            }.frame(width: 26).background(.bar)
            Divider()
            if sessionManagerPinned && sessionManagerVisible {
                sessionManager
                    .frame(width: boundedManagerWidth(managerWidth + managerDrag))
                    .frame(maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .overlay(alignment: .trailing) { managerResizeHandle }
                Divider()
            }
            terminalContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .leading) {
                    if !sessionManagerPinned {
                    sessionManager
                        .frame(width: boundedManagerWidth(managerWidth + managerDrag))
                        .frame(maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .background(OutsideClickObserver(active: sessionManagerVisible && !sessionManagerPinned && !showFolderPrompt) { eventNumber in
                            guard !model.deletingSessionItems else { return }
                            outsideDismissEvent = eventNumber
                            dismissedByOutsideClick = true
                            sessionManagerVisible = false
                        })
                        .overlay(alignment: .trailing) { managerResizeHandle }
                        .shadow(color: .black.opacity(0.25), radius: 6, x: 3)
                        .offset(x: sessionManagerVisible ? 0 : -boundedManagerWidth(managerWidth) - 16)
                        .opacity(sessionManagerVisible ? 1 : 0)
                        .allowsHitTesting(sessionManagerVisible)
                        .accessibilityHidden(!sessionManagerVisible)
                    }
                }
                .clipped()
        }
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .onChange(of: sessionManagerVisible) { _, visible in
            if visible {
                if let row = lastSessionRow, let id = row.profileID,
                   let profile = model.profiles.first(where: { $0.id == id }),
                   row.location != .favorites || profile.favorite {
                    selectedRows = [row]
                    managerListFocused = true
                } else {
                    sessionSearchFocused = true
                }
            } else {
                lastSessionRow = selectedRows.count == 1 ? selectedRows.first : nil
                managerListFocused = false
                selectedRows.removeAll()
                pasteNotice = nil
                sessionSearchFocused = false
                if !dismissedByOutsideClick {
                    DispatchQueue.main.async {
                        guard !sessionManagerVisible, let connection = model.selectedConnection,
                              !connection.showingSFTP else { return }
                        connection.terminal.window?.makeFirstResponder(connection.terminal)
                    }
                }
                dismissedByOutsideClick = false
            }
        }
        .onChange(of: search) { _, _ in
            lastSessionRow = nil
            selectedRows = []
            if !search.isEmpty { sessionsExpanded = true }
        }
        .onChange(of: selectedRows) { _, rows in
            model.selectedProfile = rows.count == 1 ? rows.first?.profileID : nil
            if rows.count == 1, let row = rows.first {
                if row.location == .folder { model.selectedFolder = row.folderPath }
                else if let profile = model.profiles.first(where: { $0.id == row.profileID }) { model.selectedFolder = profile.folder }
            }
        }
        .overlay(alignment: .bottom) {
            if !showingSettings { OperationStatusView(model: model) }
        }
        .frame(minWidth: 850, minHeight: 540)
        .toolbar {
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .navigation) { connectionToolbar }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) { connectionToolbar }
            }
            ToolbarItem(placement: .principal) {
                HStack(spacing: 10) {
                    SavedSessionSearchField(model: model).frame(width: 190, height: 24)

                }.controlSize(.small)
            }
        }
        .background(TabKeyboardShortcuts(model: model).frame(width: 0, height: 0))
        .sheetWithoutAnimation(isPresented: $model.fullBackupExport) { FullBackupExportView(model: model) }
        .sheetWithoutAnimation(item: $model.lockedBackup) { BackupUnlockView(model: model, backup: $0) }
        .sheetWithoutAnimation(item: $model.configurationImport) { ConfigurationImportView(model: model, backup: $0) }
        .sheetWithoutAnimation(item: $model.importPreview) { SessionImportView(model: model, preview: $0) }
        .sheetWithoutAnimation(item: $model.mobaXtermImport) { MobaXtermImportView(model: model, preview: $0) }
        .sheetWithoutAnimation(isPresented: $model.quickConnect) {
            QuickConnectView(
                dismiss: { model.quickConnect = false },
                model: model,
                presentingWindow: { NSApp.keyWindow }
            )
            .frame(minWidth: 520, idealWidth: 600)
        }
        .sheetWithoutAnimation(item: $model.bulkEditing) { BulkSessionEditor(model: model, request: $0) }
        .sheetWithoutAnimation(item: $model.editing) { ProfileEditor(model: model, draft: $0) }
        .modifier(TemporaryTabEditorSheet(model: model))
        .onChange(of: model.newFolderPrompt) { _, value in showFolderPrompt = value }
        .alert("New Folder", isPresented: $showFolderPrompt) {
            TextField("Folder name", text: $folderName)
            Button("Cancel", role: .cancel) { folderName = ""; model.newFolderPrompt = false }
            Button("Create") {
                let path = model.selectedFolder.map { $0 + "/" + folderName } ?? folderName
                let before = Set(model.folders)
                model.createFolder(path)
                if let created = model.selectedFolder, !before.contains(created), model.folders.contains(created) {
                    let parts = created.split(separator: "/")
                    for count in 1..<parts.count { expandedFolders.insert(parts.prefix(count).joined(separator: "/")) }
                    sessionsExpanded = true
                    search = ""
                    sessionManagerVisible = true
                    DispatchQueue.main.async {
                        selectedRows = [SessionRowID.folder(created)]
                        managerListFocused = true
                    }
                }
                folderName = ""; model.newFolderPrompt = false
            }
        }
        .alert("Rename Folder", isPresented: $showRenamePrompt) {
            TextField("Folder name", text: $renameValue)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                if let renameFolder { model.renameFolder(renameFolder, to: renameValue) }
            }
        }
        .alert("muty", isPresented: Binding(get: { model.errorMessage != nil },
                                            set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .withoutPresentationAnimation(when: [showFolderPrompt, showRenamePrompt, model.errorMessage != nil])
        .onAppear { fontSize = min(30, max(9, fontSize.isFinite ? fontSize : 13)) }
    }
    private func deleteFromManager(_ rows: Set<SessionRowID>) {
        model.deleteSelectedItems(rows)
        sessionManagerVisible = true
        DispatchQueue.main.async { sessionSearchFocused = true }
    }

    private func toggleSessionManager() {
        // The outside-click monitor has already closed the panel for this event.
        if let event = NSApp.currentEvent, event.eventNumber == outsideDismissEvent { return }
        sessionManagerVisible.toggle()
    }

    private func boundedManagerWidth(_ width: CGFloat) -> CGFloat {
        min(620, max(220, width.isFinite ? width : 280))
    }

    private var managerTextSize: Int { min(15, max(10, managerFontSize)) }
    private var managerTextFont: Font { .system(size: CGFloat(managerTextSize)) }

    private func connectFromManager(_ profiles: [SessionProfile]) {
        let previous = model.selectedTab
        for profile in profiles { model.connect(profile) }
        if model.selectedTab != previous && !sessionManagerPinned { sessionManagerVisible = false }
    }

    private var managerResizeHandle: some View {
        Rectangle().fill(.clear)
            .frame(width: 8)
            .overlay(alignment: .trailing) { Divider() }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($managerDrag) { value, width, _ in width = value.translation.width }
                .onEnded { value in managerWidth = boundedManagerWidth(managerWidth + value.translation.width) })
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.set() }
                else { NSCursor.arrow.set() }
            }
    }

    private var treeOrderPicker: some View {
        Picker("Arrange Tree", selection: $manualOrder) {
            Text("Sort by Name").tag(false)
            Text("Manual Order").tag(true)
        }.labelsHidden().pickerStyle(.inline)
    }

    private var managerToolbar: some View {
        let bulkCount = model.sessionsForBulkEdit(selectedRows).count
        let profile = selectedRows.count == 1 ? model.profiles.first { $0.id == selectedRows.first?.profileID } : nil
        return ManagerActionBar(height: 30) {
            Button("New Session", systemImage: "plus") {
                var profile = SessionProfile()
                profile.folder = pasteDestination(selectedRows)
                model.editing = ProfileDraft(new: profile)
            }.disabled(model.readOnly).help("New Session")
            Button("New Folder", systemImage: "folder.badge.plus") {
                model.selectedFolder = pasteDestination(selectedRows)
                model.newFolderPrompt = true
            }.disabled(model.readOnly).help("New Folder")
            Button(profile == nil ? "Bulk Edit Selected Sessions…" : "Edit Session…", systemImage: "pencil") {
                if let profile { model.editing = ProfileDraft(profile) }
                else { model.editSelectedSessions(selectedRows) }
            }
            .disabled(bulkCount == 0 || model.readOnly)
            .help(profile == nil ? "Bulk Edit \(bulkCount) Sessions" : "Edit Session")
            Rectangle().fill(.primary.opacity(0.25)).frame(width: 2, height: 18)
            Menu {
                treeOrderPicker
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .foregroundStyle(manualOrder ? Color.accentColor : Color.primary)
            }
            .panelIconMenu()
            .accessibilityLabel("Arrange Tree")
            .help(manualOrder ? "Arrange Tree — Manual Order" : "Arrange Tree — Sort by Name")
            Menu {
                ForEach(10...15, id: \.self) { size in
                    Button {
                        managerFontSize = size
                    } label: {
                        if size == managerTextSize { Label("\(size) pt", systemImage: "checkmark") }
                        else { Text("\(size) pt") }
                    }
                }
            } label: { Image(systemName: "textformat.size") }
                .panelIconMenu()
                .accessibilityLabel("Text Size").help("Session Manager Text Size")
            Button {
                sessionManagerPinned.toggle()
                if !sessionManagerPinned { sessionManagerVisible = false }
            } label: {
                Image(systemName: sessionManagerPinned ? "pin.fill" : "pin")
            }.buttonStyle(PanelIconStyle(active: sessionManagerPinned))
                .help(sessionManagerPinned ? "Unpin Session Manager" : "Keep Session Manager open")
                .accessibilityLabel(sessionManagerPinned ? "Unpin Session Manager" : "Pin Session Manager")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sessionManager: some View {
            let matches = search.isEmpty ? [] : SavedSessionSearch.matches(model.profiles, query: search)
            return VStack(spacing: 0) {
                HStack(spacing: 2) {
                    Text("Session Manager").panelTitle()
                    Spacer()
                    if selectedRows.count > 1 {
                        Text("\(selectedRows.count) selected")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Button { sessionManagerVisible = false } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    }.buttonStyle(PanelIconStyle()).help("Close Session Manager")
                }.padding(.leading, 10).padding(.trailing, 6).frame(height: 32)
                Divider()
                managerToolbar
                SettingsSearchField(placeholder: "Search sessions", text: $search,
                                    focus: $sessionSearchFocused, fontSize: CGFloat(managerTextSize))
                    .frame(height: 24)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                List(selection: $selectedRows) {
                    if !search.isEmpty {
                        DisclosureGroup(isExpanded: $sessionsExpanded) {
                            SessionSearchBranch(parent: nil, profiles: matches, model: model, textFont: managerTextFont)
                        } label: {
                            Label { Text("Sessions").foregroundStyle(.primary) } icon: {
                                Image(systemName: "folder.fill").foregroundStyle(.blue)
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
                    } else {
                        DisclosureGroup(isExpanded: $favoritesExpanded) {
                            ForEach(model.profiles.filter(\.favorite)) { profile in
                                SessionRow(profile: profile, model: model, textFont: managerTextFont)
                                    .tag(SessionRowID(profileID: profile.id, location: .favorites))
                            }
                            if !model.profiles.contains(where: \.favorite) {
                                Text("Mark sessions with a star to add them here.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } label: {
                            Label("Favorites", systemImage: "star.fill").font(managerTextFont).foregroundStyle(.yellow).padding(.vertical, 2)
                        }.listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
                        DisclosureGroup(isExpanded: $sessionsExpanded) {
                            FolderBranch(parent: nil, tree: model.sessionTree(manual: manualOrder), model: model, textFont: managerTextFont, manual: manualOrder, expandedFolders: $expandedFolders)
                        } label: {
                            Label { Text("Sessions").font(managerTextFont) } icon: { Image(systemName: "folder.fill").foregroundStyle(.blue) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                                .background {
                                    if !model.readOnly {
                                        TreeDragRow(key: nil, parent: nil, folder: nil, model: model)
                                    }
                                }
                                .background(rootDropTarget ? Color.accentColor.opacity(0.25) : Color.clear)
                                .dropDestination(for: String.self) { items, _ in
                                    model.dropSessions(items, into: nil)
                                } isTargeted: { rootDropTarget = $0 }

                        }.tag(SessionRowID.folder(nil))
                        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))

                    }
                }
                .id(search)
                .background {
                    if search.isEmpty && !model.readOnly {
                        TreeDragRow(key: nil, parent: nil, folder: nil, model: model, monitorOnly: true)
                    }
                }
                .focused($managerListFocused)
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .windowBackgroundColor))
                // Let SwiftUI own the outline's scroll geometry during selection updates.
                .scrollIndicators(.visible)
                .overlay {
                    if !search.isEmpty, matches.isEmpty {
                        VStack(spacing: 8) {
                            Text("No matching sessions").foregroundStyle(.secondary)
                            Button("Clear Search") { search = "" }
                        }.padding(12)
                    }
                }
                .environment(\.defaultMinListRowHeight, CGFloat(managerTextSize + 6))
                .font(managerTextFont)
                .controlSize(.small)
                .background(SessionManagerCommands(active: sessionManagerVisible,
                    copy: { copyFromManager(selectedRows, cut: false) },
                    cut: { copyFromManager(selectedRows, cut: true) },
                    paste: { pasteIntoSessionManager(selectedRows) }))
                .contextMenu(forSelectionType: SessionRowID.self) { ids in
                    let canCopy = ids.contains { $0.profileID != nil || $0.folderPath != nil }
                    let profile = ids.count == 1 ? model.profiles.first { $0.id == ids.first?.profileID } : nil
                    let hasFolder = ids.contains { $0.location == .folder }
                    if ids.count > 1 {
                        let selected = Set(ids.compactMap(\.profileID))
                        if !selected.isEmpty {
                            Button("Connect Selected Sessions") {
                                connectFromManager(model.profiles.filter { selected.contains($0.id) })
                            }
                        }
                        if !selected.isEmpty {
                            Menu("Move to Folder") {
                                Button("Sessions (Root)") { model.dropSessions(selected.map { "muty-session:" + $0.uuidString }, into: nil) }
                                ForEach(model.folders, id: \.self) { folder in
                                    Button(folder) { model.dropSessions(selected.map { "muty-session:" + $0.uuidString }, into: folder) }
                                }
                            }.disabled(model.readOnly)
                        }
                        Button("Bulk Edit Selected Sessions…") { model.editSelectedSessions(ids) }
                            .disabled(model.readOnly || model.sessionsForBulkEdit(ids).isEmpty)
                    } else if let profile {
                        SessionActions(profile: profile, model: model) { connectFromManager([profile]) }
                    } else if let row = ids.first, row.location == .folder {
                        Button("New Session…") {
                            var profile = SessionProfile(); profile.folder = row.folderPath
                            model.editing = ProfileDraft(new: profile)
                        }.disabled(model.readOnly)
                        Button(row.folderPath == nil ? "New Folder…" : "New Subfolder…") {
                            model.selectedFolder = row.folderPath; model.newFolderPrompt = true
                        }.disabled(model.readOnly)
                        if let path = row.folderPath {
                            Menu("Folder Color") {
                                Button("Default") { model.setFolderColor(nil, for: path) }
                                Divider()
                                ForEach(["Red", "Orange", "Yellow", "Green", "Blue", "Purple"], id: \.self) { color in
                                    Button {
                                        model.setFolderColor(color, for: path)
                                    } label: {
                                        HStack {
                                            Circle().fill(sessionColor(color)).frame(width: 8, height: 8)
                                            Text(color)
                                            if model.folderColor(path) == color { Image(systemName: "checkmark") }
                                        }
                                    }
                                }
                            }
                            Button("Rename Folder…") {
                                renameFolder = path; renameValue = path; showRenamePrompt = true
                            }.disabled(model.readOnly)
                        }
                        Button("Bulk Edit Sessions…") { model.editFolderSessions(row.folderPath) }.disabled(model.readOnly)
                    }
                    if !ids.isEmpty { Divider() }
                    Button("Cut") { copyFromManager(ids, cut: true) }.disabled(!canCopy || model.readOnly)
                    Button("Copy") { copyFromManager(ids, cut: false) }.disabled(!canCopy || model.readOnly)
                    Button("Paste") { pasteIntoSessionManager(ids) }.disabled(model.sessionClipboard == nil || model.readOnly)
                    Divider()
                    Menu("Arrange Tree") {
                        treeOrderPicker
                    }
                    if let profile {
                        Divider()
                        Button("Delete Session", role: .destructive) {
                            model.delete(profile)
                            sessionManagerVisible = true
                            DispatchQueue.main.async { sessionSearchFocused = true }
                        }.disabled(model.readOnly)
                    } else if ids.count > 1 || hasFolder {
                        Divider()
                        Button("Delete Selected Items…", role: .destructive) { deleteFromManager(ids) }.disabled(model.readOnly)
                    }
                } primaryAction: { ids in
                    if ids.count == 1, let id = ids.first, let profile = model.profiles.first(where: { $0.id == id.profileID }) {
                        connectFromManager([profile])
                    }
                }
                if let notice = pasteNotice {
                    Text(notice.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .task(id: notice.id) {
                            do { try await Task.sleep(for: .seconds(3)) }
                            catch { return }
                            if pasteNotice?.id == notice.id { pasteNotice = nil }
                        }
                }
            }
            .onKeyPress(.escape) {
                guard sessionManagerVisible, model.sessionClipboard?.cut == true else { return .ignored }
                model.sessionClipboard = nil
                pasteNotice = nil
                return .handled
            }
    }

    private func copyFromManager(_ rows: Set<SessionRowID>, cut: Bool) {
        guard !model.readOnly, rows.contains(where: { $0.profileID != nil || $0.folderPath != nil }) else { return }
        model.copySessionItems(rows, cut: cut)
        pasteNotice = cut ? nil : (UUID(), "Copied to Session Manager clipboard")
    }

    private func pasteIntoSessionManager(_ rows: Set<SessionRowID>) {
        let destination = pasteDestination(rows)
        guard let message = model.pasteSessionItems(into: destination) else {
            pasteNotice = nil
            return
        }
        pasteNotice = (UUID(), message)
        sessionsExpanded = true
        if let destination {
            let parts = destination.split(separator: "/")
            for index in parts.indices { expandedFolders.insert(parts[...index].joined(separator: "/")) }
        }
    }

    private func pasteDestination(_ rows: Set<SessionRowID>) -> String? {
        if rows.count == 1, let row = rows.first {
            if row.location == .folder { return row.folderPath }
            if let profile = model.profiles.first(where: { $0.id == row.profileID }) { return profile.folder }
        }
        return model.selectedFolder
    }

    private var terminalContent: some View {
            VStack(spacing: 0) {
                if model.tabs.isEmpty {
                    EmptyWorkspace(model: model)
                } else {
                    TerminalWorkspace(model: model) { connection in
                        SessionPane(connection: connection, model: model, fontSize: fontSize,
                            scrollback: Int(scrollback.isFinite ? max(1000, min(50000, scrollback)) : 10000), theme: (model.profiles.first(where: { $0.id == connection.profile.id }) ?? connection.profile).terminalTheme ?? theme,
                            optionAsMetaKey: optionAsMetaKey, fontName: fontName,
                            selected: model.selectedTab == connection.id)
                    }

                }
                if showButtonBar, let connection = model.selectedConnection {
                    SessionButtonBar(connection: connection, model: model)
                }
            }
    }

    @ViewBuilder private var connectionToolbar: some View {
        if let connection = model.selectedConnection, connection.profile.connectionType != .files {
            HStack(spacing: 14) {
                ConnectionToolbarButtons(connection: connection) { model.reconnect(connection) }
            }
            .buttonStyle(.plain)
            .font(.system(size: 17, weight: .medium))
            .padding(.leading, 8)
            .fixedSize()
        }
    }
}

private struct TemporaryTabEditorSheet: ViewModifier {
    let model: AppModel
    func body(content: Content) -> some View {
        content.sheetWithoutAnimation(item: Binding(get: { model.editingTabConnection }, set: { model.editingTab = $0?.id })) { connection in
            ProfileEditor(model: model, draft: ProfileDraft(connection.profile, fromTemporaryTab: true), onSave: { updated in
                try model.updateTemporaryTab(connection, profile: updated)
            })
        }
    }
}

private struct SessionButtonBar: View {
    @Bindable var connection: SSHConnection
    let model: AppModel

    var body: some View {
        if model.splitMode != "none" || !connection.showingSFTP {
            VStack(spacing: 0) {
                Divider()
                SendStringButtonBar(model: model, tabSelection: $connection.buttonBarSelection)
                    .disabled(connection.showingSFTP)
            }
        }
    }
}

struct SessionModePicker: View {
    let connection: SSHConnection
    let model: AppModel

    var body: some View {
        HStack(spacing: 2) {
            Button("SSH") {
                model.selectTab(connection.id)
                connection.showingSFTP = false
                connection.terminal.window?.makeFirstResponder(connection.terminal)
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(connection.showingSFTP ? Color.clear : Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
            Button("SFTP") {
                model.selectTab(connection.id)
                if connection.running {
                    connection.openFileBrowser(app: model)
                } else {
                    connection.showingSFTP = true
                }
            }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(connection.showingSFTP ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                .disabled(connection.running && !connection.canOpenSFTP && connection.fileBrowser == nil)
        }
        .buttonStyle(.plain).font(.system(size: 11))
        .fixedSize()
    }
}

struct SessionTab: View {
    let connection: SSHConnection
    let model: AppModel
    let selected: Bool
    let activePane: Bool
    let select: () -> Void
    let close: () -> Void
    let dragHandle: TabDragHandle
    @ViewState private var tunnelsVisible = false
    @ViewState private var renaming = false
    @ViewState private var nameDraft = ""
    @ViewState private var closeHovered = false

    @ViewBuilder private var connectionIndicator: some View {
        if connection.profile.connectionType == .files {
            Image(systemName: "folder.fill").foregroundStyle(Color.accentColor).help("Files")
        } else if !connection.running && connection.status != "Not Started" {
            Circle().fill(.red).help("Disconnected").accessibilityLabel("Disconnected")
        } else if connection.running && (connection.profile.connectionType == .localShell || connection.transportReady) {
            Circle().fill(connection.hasUnreadOutput ? Color.blue : Color.green)
                .help(connection.hasUnreadOutput ? "New terminal output" : "Session active")
                .accessibilityLabel(connection.hasUnreadOutput ? "Session active, new terminal output" : "Session active")
        } else {
            Circle().fill(.yellow).help("Connecting / waiting for SSH transport").accessibilityLabel("Connecting")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: select) {
                HStack(spacing: 7) {
                    connectionIndicator.frame(width: 6, height: 6)
                    if let index = model.tabs.firstIndex(where: { $0.id == connection.id }), index < 9 {
                        Text("⌘\(index + 1)").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    if connection.isLogging { Image(systemName: "record.circle.fill").foregroundStyle(.red).accessibilityLabel("Recording session") }
                    if connection.finishingLog { ProgressView().controlSize(.mini).accessibilityLabel("Saving log") }
                    let title = model.tabTitle(connection)
                    ViewThatFits(in: .horizontal) {
                        Text(title).fixedSize(horizontal: true, vertical: false)
                        Text(title)
                            .truncationMode(.middle)
                            .modifier(SessionTabHelp(connection: connection, title: title + "\n" + connection.profile.endpoint))
                    }
                    .lineLimit(1)
                }.padding(.vertical, 1)
            }
            .buttonStyle(.plain)
            .overlay {
                GeometryReader { geometry in
                    dragHandle
                        .workspaceFrame(geometry.frame(in: .named("mutyWorkspace")))
                        .accessibilityHidden(true)
                }
            }
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .background(closeHovered ? Color.primary.opacity(0.12) : .clear,
                                in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { closeHovered = $0 }
            .help("Close tab").accessibilityLabel("Close tab")
        }
        .padding(.horizontal, 9)
        .frame(minWidth: 100, maxWidth: 240)
        .background(selected ? (activePane ? Color.accentColor.opacity(0.28) : Color.secondary.opacity(0.14)) : .clear,
                    in: RoundedRectangle(cornerRadius: 7))
        .clipped()
        .contentShape(Rectangle())
        .contextMenu {
            if connection.profile.connectionType != .files {
                if connection.profile.connectionType != .files {
                    Button(connection.profile.connectionType == .localShell ? "Restart Shell" : "Reconnect") { model.reconnect(connection) }
                    Button(connection.profile.connectionType == .localShell ? "Stop Shell" : "Disconnect") { connection.disconnect(preservingLocalBrowser: true) }.disabled(!connection.running)
                    if !connection.running && connection.profile.connectionType == .ssh && connection.profile.authentication.supportsPassword {
                        Button("Enter Password Again…") { model.reconnect(connection, mode: .promptForPassword) }
                    }
                    Divider()
                    SessionLoggingMenu(connection: connection, model: model)
                    Divider()
                }
                if connection.activeTunnels != nil {
                    Button("Manage Tunnels…") { tunnelsVisible = true }
                }
            }
            Button("Rename Tab…") {
                nameDraft = connection.tabName ?? connection.profile.name
                renaming = true
            }
            if let source = model.splitGroups.firstIndex(where: { $0.tabs.contains(connection.id) }),
               model.splitGroups.count == 2 {
                let destination = source == 0 ? 1 : 0
                Button(moveDestinationTitle(source: source)) {
                    model.moveTab(connection.id, to: destination)
                }
            }
            if connection.profile.connectionType != .files {
                Button("Duplicate Tab") { model.duplicateTab(connection) }
            }
            if !connection.temporary {
                let savedProfile = model.profiles.first { $0.id == connection.profile.id }
                Button("Saved Session Settings…") {
                    if let savedProfile { model.editing = ProfileDraft(savedProfile) }
                }.disabled(savedProfile == nil)
                if connection.profile.connectionType != .files, let savedProfile {
                    SessionPasswordAction(profile: savedProfile, model: model)
                }
            } else if connection.profile.connectionType != .files {
                Button("Temporary Tab Settings…") { model.editingTab = connection.id }
                Button("Save as Session…") { model.saveTemporaryProfile(connection) }
            }
            Divider()
            Button("Close Tab") { model.close(connection) }
        }
        .sheetWithoutAnimation(isPresented: $tunnelsVisible) {
            if let tunnels = connection.activeTunnels { ActiveTunnelsView(manager: tunnels, model: model, connection: connection) }
        }
        .alert("Rename Tab", isPresented: $renaming) {
            TextField("Tab name", text: $nameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                model.renameTab(connection, to: name.isEmpty ? nil : name)
            }
        } message: {
            Text("Changes only this tab. Leave empty to use the session name.")
        }
        .withoutPresentationAnimation(when: renaming)
    }

    private func moveDestinationTitle(source: Int) -> String {
        switch model.splitMode {
        case "right":
            return source == 0 ? "Move to Right Pane" : "Move to Left Pane"
        case "bottom":
            return source == 0 ? "Move to Bottom Pane" : "Move to Top Pane"
        default:
            return "Move to Other Pane"
        }
    }
}

private struct SessionPane: View {
    @AppStorage("showStatusBar") private var showStatusBar = true
    let connection: SSHConnection
    let model: AppModel
    let fontSize: Double
    let scrollback: Int
    let theme: String
    let optionAsMetaKey: Bool
    let fontName: String
    let selected: Bool
    @ViewState private var tunnelsVisible = false

    @ViewState private var searchVisible = false
    @ViewState private var terminalQuery = ""
    @ViewState private var searchOptions = SearchOptions()
    @ViewState private var searchStatus = ""
    @ViewState private var pendingSearch: Task<Void, Never>?
    @ViewState private var searchRequest = UUID()

    private func openSearch() {
        model.selectTab(connection.id)
        searchVisible = true
        searchRequest = UUID()
    }

    private func resetSearch() {
        pendingSearch?.cancel()
        pendingSearch = nil
        searchStatus = ""
        connection.terminal.searchView.clearSearch()
        connection.terminal.searchView.setSearchSelectionHighlight(false)
    }

    private func closeSearch() {
        resetSearch()
        searchVisible = false
        connection.terminal.window?.makeFirstResponder(connection.terminal)
    }

    private func scheduleSearch() {
        resetSearch()
        guard searchVisible, !terminalQuery.isEmpty else { return }
        pendingSearch = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            findInTerminal(backward: false)
        }
    }

    private func findInTerminal(backward: Bool) {
        pendingSearch?.cancel()
        pendingSearch = nil
        guard !terminalQuery.isEmpty else { resetSearch(); return }
        let terminal = connection.terminal.searchView
        if searchOptions.regex, (try? NSRegularExpression(pattern: terminalQuery)) == nil {
            terminal.clearSearch()
            searchStatus = "Invalid regex"
            return
        }
        terminal.setSearchSelectionHighlight(true)
        let found = backward ? terminal.findPrevious(terminalQuery, options: searchOptions)
                             : terminal.findNext(terminalQuery, options: searchOptions)
        guard found else { searchStatus = "No match"; return }
        // Count one extra result to distinguish exactly 1,000 from a capped count.
        let count = terminal.searchMatchSummary(terminalQuery, options: searchOptions, limit: 1001)
        let total = count.total > 1000 ? "1000+" : String(count.total)
        searchStatus = count.index > 0 && count.index <= 1000 ? "\(count.index)/\(total)" : total
    }

    private var terminalSearchBar: some View {
        HStack(spacing: 4) {
            TerminalSearchField(text: $terminalQuery, options: $searchOptions, request: searchRequest, cancel: closeSearch,
                                focusOnAppear: true, submit: findInTerminal)
                .frame(minWidth: 65, maxWidth: .infinity).frame(height: 24)
            if !searchStatus.isEmpty {
                Text(searchStatus).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
            Button { findInTerminal(backward: true) } label: { Image(systemName: "chevron.up") }
                .accessibilityLabel("Previous match")
                .help("Previous match (Shift-Return)")
            Button { findInTerminal(backward: false) } label: { Image(systemName: "chevron.down") }
                .accessibilityLabel("Next match")
                .help("Next match (Return)")
            Button(action: closeSearch) { Image(systemName: "xmark") }.accessibilityLabel("Close search")
                .help("Close search (Esc)")
        }
        .controlSize(.small)
        .padding(8)
        .frame(maxWidth: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.5)))
        .padding(10)
        .onAppear { if !terminalQuery.isEmpty { scheduleSearch() } }
        .onDisappear { resetSearch() }
        .onChange(of: terminalQuery) { _, _ in scheduleSearch() }
        .onChange(of: searchOptions) { _, _ in scheduleSearch() }
    }

    private var paneVisible: Bool {
        model.splitGroups.isEmpty
            ? model.selectedTab == connection.id
            : model.splitGroups.contains { $0.selected == connection.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            if connection.profile.tunnelOnly && !connection.transportReady {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Tunnel only · " + connection.status, systemImage: "network")
                    Text("No shell is started. Closing or disconnecting this tab stops the forwards.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(connection.profile.forwards) { rule in
                        Text(rule.route(server: connection.profile.host) + (rule.enabled == false ? " · Off" : connection.running ? " · Waiting for SSH" : " · Not listening"))
                            .font(.caption.monospaced())
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            if connection.profile.connectionType == .files {
                if let browser = connection.fileBrowser {
                    SFTPBrowserView(browser: browser, endpoint: "Files", visible: selected, watchDirectories: paneVisible)
                }
            } else {
            TerminalPane(connection: connection, fontSize: fontSize,
                         visible: !connection.showingSFTP && !(connection.profile.tunnelOnly && connection.transportReady) && (model.splitGroups.isEmpty
                             ? model.selectedTab == connection.id
                             : model.splitGroups.contains { $0.selected == connection.id }),
                         selected: selected && !connection.showingSFTP && !(connection.profile.tunnelOnly && connection.transportReady),
                         onSelect: { [weak model, weak connection] in
                             if let connection { model?.selectTab(connection.id) }
                         }, isCurrentSelection: { model.selectedTab == connection.id })
                .opacity(connection.showingSFTP || (connection.profile.tunnelOnly && connection.transportReady) ? 0 : 1)
                .allowsHitTesting(!connection.showingSFTP && !(connection.profile.tunnelOnly && connection.transportReady))
                .accessibilityHidden(connection.showingSFTP || (connection.profile.tunnelOnly && connection.transportReady))
                .overlay {
                    if connection.profile.tunnelOnly && connection.transportReady, let manager = connection.activeTunnels {
                        TunnelOnlyPane(manager: manager, server: connection.profile.host) { tunnelsVisible = true }
                    }
                }
                .overlay {
                    if connection.showingSFTP && (connection.fileBrowser == nil || (connection.profile.connectionType == .ssh && !connection.running)) {
                        SFTPConnectionPlaceholder(connection: connection, model: model, selected: selected)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: .windowBackgroundColor))
                    } else if connection.showingSFTP, let browser = connection.fileBrowser {
                        SFTPBrowserView(browser: browser, endpoint: connection.profile.displayEndpoint(),
                                        visible: model.splitGroups.isEmpty
                                            ? model.selectedTab == connection.id
                                            : model.splitGroups.contains { $0.selected == connection.id })
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: .windowBackgroundColor))
                            .clipped()
                    }
                }
            }
            if showStatusBar && connection.profile.connectionType != .files &&
                (model.splitMode != "none" || connection.profile.connectionType.usesSSH || connection.error != nil || (!connection.running && connection.status != "Not Started")) {
                VStack(spacing: 0) {
                    Divider()
                    ConnectionStatusBar(connection: connection, visible: paneVisible) { tunnelsVisible = true }
                }
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            }
        }
        .overlay(alignment: .topTrailing) {
            if searchVisible && !connection.showingSFTP && !connection.profile.tunnelOnly {
                terminalSearchBar
            }
        }
        .onChange(of: model.terminalFindRequest) { _, _ in
            if selected && !connection.showingSFTP { openSearch() }
        }
        .onChange(of: selected && connection.showingSFTP) { _, selected in
            if selected, connection.showingSFTP, let window = connection.terminal.window,
               window.firstResponder is ReconnectTerminalView {
                window.makeFirstResponder(nil)
            }
            if selected, connection.showingSFTP {
                DispatchQueue.main.async {
                    guard model.selectedTab == connection.id, connection.showingSFTP,
                          NSApp.modalWindow == nil, connection.terminal.window?.attachedSheet == nil else { return }
                    connection.fileBrowser?.activateEditorIfOpen()
                }
            }
        }.sheetWithoutAnimation(isPresented: $tunnelsVisible) {
            if let tunnels = connection.activeTunnels { ActiveTunnelsView(manager: tunnels, model: model, connection: connection) }
        }.onAppear { [model, connection] in
            applySettings()
            openSFTPIfNeeded()
            connection.terminal.onFindRequested = { [weak model, weak connection] in
                guard let model, let connection else { return }
                model.selectTab(connection.id)
                model.requestFind()
            }
            connection.terminal.reconnectOnReturn = { [weak model, weak connection] in
                guard let connection, let model, !connection.running else { return false }
                model.reconnect(connection)
                return true
            }
        }
            .onChange(of: connection.canOpenSFTP) { _, _ in openSFTPIfNeeded() }
            .onChange(of: scrollback) { _, _ in applySettings() }
            .onChange(of: theme) { _, _ in applySettings() }
            .onChange(of: optionAsMetaKey) { _, _ in applySettings() }
            .onChange(of: fontName) { _, _ in connection.setFontSize(fontSize) }
    }

    private func openSFTPIfNeeded() {
        if connection.profile.connectionType == .files, connection.fileBrowser == nil {
            connection.restoreSFTPOnReady = false
            connection.openFileBrowser(app: model)
            return
        }
        guard connection.profile.connectionType == .ssh,
              !connection.profile.sshEnabled, connection.profile.sftpEnabled,
              !connection.profile.tunnelOnly, connection.canOpenSFTP, connection.fileBrowser == nil else { return }
        connection.openFileBrowser(app: model)
    }

    private func applySettings() {
        connection.setScrollback(scrollback)
        connection.setTheme(theme)
        connection.setOptionAsMeta(optionAsMetaKey)
    }
}

private struct SessionActions: View {
    let profile: SessionProfile
    let model: AppModel
    let connect: () -> Void
    var body: some View {
        Button("Connect", action: connect)
        Button("Edit Session…") { model.editing = ProfileDraft(profile) }.disabled(model.readOnly)
        Button(profile.favorite ? "Remove from Favorites" : "Add to Favorites") {
            model.toggleFavorite(profile)
        }.disabled(model.readOnly)
        Menu("Move to Folder") {
            Button("Sessions (Root)") { model.move(profile, to: nil) }
            ForEach(model.folders, id: \.self) { folder in
                Button(folder) { model.move(profile, to: folder) }
            }
        }.disabled(model.readOnly)
        Button("Duplicate Session") { model.duplicate(profile) }.disabled(model.readOnly)
        SessionPasswordAction(profile: profile, model: model)
    }
}

private struct SessionPasswordAction: View {
    let profile: SessionProfile
    let model: AppModel

    var body: some View {
        if profile.connectionType == .ssh && profile.authentication.supportsPassword
            && (profile.savePassword || profile.credentialID != nil) {
            Button(profile.credentialID == nil ? "Forget Saved Password…" : "Unlink Shared Credential…") {
                model.forgetSavedPassword(profile)
            }.disabled(model.readOnly)
        }
    }
}

private struct SessionRow: View {
    let profile: SessionProfile
    let model: AppModel
    let textFont: Font
    var body: some View {
        HStack(spacing: 6) {
            SessionProfileLabel(profile: profile).font(textFont)
                .opacity(model.sessionClipboard?.isCut(folder: profile.folder, profileID: profile.id) == true ? 0.45 : 1)
                .background(SessionHostnameTooltip(text: profile.endpoint))
            Spacer(minLength: 4)
            Button { model.toggleFavorite(profile) } label: {
                Image(systemName: profile.favorite ? "star.fill" : "star")
                    .foregroundStyle(profile.favorite ? Color.yellow : Color.secondary)
            }.buttonStyle(.borderless).disabled(model.readOnly)
                .help(profile.favorite ? "Remove from Favorites" : "Add to Favorites")
        }.padding(.vertical, 2).frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
            .contentShape(Rectangle())
            .draggable("muty-session:" + profile.id.uuidString) {
                Label { Text(profile.name) } icon: { SessionProfileIcon(profile: profile) }
                    .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
    }
}

private struct SessionHostnameTooltip: NSViewRepresentable {
    let text: String

    final class TooltipView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> TooltipView { TooltipView() }

    func updateNSView(_ view: TooltipView, context: Context) {
        view.toolTip = text
    }
}

private struct SessionSearchBranch: View {
    let parent: String?
    let profiles: [SessionProfile]
    let model: AppModel
    let textFont: Font

    private var children: [String] {
        let prefix = parent.map { $0 + "/" } ?? ""
        return Set(profiles.compactMap { profile -> String? in
            guard let folder = profile.folder, folder.hasPrefix(prefix) else { return nil }
            let remainder = folder.dropFirst(prefix.count)
            guard let next = remainder.split(separator: "/").first else { return nil }
            return prefix + next
        }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        ForEach(children, id: \.self) { folder in
            SessionSearchFolder(folder: folder, profiles: profiles, model: model, textFont: textFont)
        }
        ForEach(profiles.filter { $0.folder == parent }) { profile in
            SessionRow(profile: profile, model: model, textFont: textFont)
                .tag(SessionRowID(profileID: profile.id, location: .search))
        }
    }
}

private struct SessionSearchFolder: View {
    let folder: String
    let profiles: [SessionProfile]
    let model: AppModel
    let textFont: Font
    @ViewState private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            AnyView(SessionSearchBranch(parent: folder, profiles: profiles, model: model, textFont: textFont))
        } label: {
            Label {
                Text(String(folder.split(separator: "/").last ?? "")).foregroundStyle(.primary)
            } icon: {
                FolderIconView(icon: model.folderIcon(folder), color: model.folderColor(folder).map(sessionColor) ?? .blue)
            }.font(textFont)
                .opacity(model.sessionClipboard?.isCut(folder: folder) == true ? 0.45 : 1)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
    }
}

private struct FolderBranch: View {
    let parent: String?
    let tree: [String: [AppModel.TreeItem]]
    let model: AppModel
    let textFont: Font
    let manual: Bool
    @Binding var expandedFolders: Set<String>

    var body: some View {
        ForEach(tree[parent ?? ""] ?? []) { item in
            switch item {
            case .session(let profile):
                SessionRow(profile: profile, model: model, textFont: textFont)
                    .modifier(TreeDropTarget(row: TreeDragRow(key: item.id, parent: parent, folder: nil, model: model), manual: manual))
                    .tag(SessionRowID(profileID: profile.id, location: .sessions))
            case .folder(let path):
                folder(path, key: item.id)
            }
        }
    }

    private func folder(_ path: String, key: String) -> some View {
        DisclosureGroup(isExpanded: Binding(get: { expandedFolders.contains(path) }, set: { expanded in
            if expanded { expandedFolders.insert(path) } else { expandedFolders.remove(path) }
        })) {
            AnyView(FolderBranch(parent: path, tree: tree, model: model, textFont: textFont, manual: manual, expandedFolders: $expandedFolders))
        } label: {
            Label { Text(String(path.split(separator: "/").last ?? "")).font(textFont).lineLimit(1) } icon: {
                FolderIconView(icon: model.folderIcon(path), color: model.folderColor(path).map(sessionColor) ?? .blue)
            }
                .opacity(model.sessionClipboard?.isCut(folder: path) == true ? 0.45 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .draggable(key)
                .modifier(TreeDropTarget(row: TreeDragRow(key: key, parent: parent, folder: path, model: model), manual: manual))
        }.tag(SessionRowID.folder(path))
        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
    }
}

private struct TreeDropTarget: ViewModifier {
    let row: TreeDragRow
    let manual: Bool
    @ViewState private var height: CGFloat = 0
    @ViewState private var position: TreeDragRow.Position?

    func body(content: Content) -> some View {
        target(content).background(row)
            .background(position == .inside ? Color.accentColor.opacity(0.25) : .clear)
    }

    @ViewBuilder private func target(_ content: Content) -> some View {
        if manual && !row.model.readOnly {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .overlay(alignment: position == .before ? .top : .bottom) {
                    if position == .before || position == .after {
                        Color.accentColor.frame(height: 2).allowsHitTesting(false)
                    }
                }
                .onDrop(of: [.plainText], delegate: TreeDrop(row: row, height: height, position: $position))
        } else if let folder = row.folder {
            content
                .dropDestination(for: String.self) { items, _ in
                    row.model.dropSessions(items, into: folder)
                } isTargeted: { position = $0 ? .inside : nil }
        } else {
            content
        }
    }
}

private struct TreeDrop: DropDelegate {
    let row: TreeDragRow
    let height: CGFloat
    @Binding var position: TreeDragRow.Position?

    private func placement(_ info: DropInfo) -> TreeDragRow.Position {
        row.placement(y: info.location.y, height: height)
    }

    func dropEntered(info: DropInfo) { position = placement(info) }
    func dropExited(info: DropInfo) { position = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        position = placement(info)
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        position = nil
        let providers = info.itemProviders(for: [.plainText])
        guard providers.count == 1, let provider = providers.first else { return false }
        let destination = placement(info)
        _ = provider.loadTransferable(type: String.self) { result in
            guard case .success(let value) = result else { return }
            Task { @MainActor in row.move(value, to: destination) }
        }
        return true
    }
}

func sessionColor(_ name: String?) -> Color {
    switch name {
    case "Red": return .red
    case "Orange": return .orange
    case "Yellow": return .yellow
    case "Green": return .green
    case "Blue": return .blue
    case "Purple": return .purple
    default: return .secondary
    }
}

struct WorkspaceHeading: View {
    let symbol: String
    let title: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .multilineTextAlignment(.center)
        }
    }
}

private struct EmptyWorkspace: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 20) {
            WorkspaceHeading(symbol: "terminal", title: "Open a Session")
            VStack(spacing: 8) {
                Button(action: model.requestQuickConnect) {
                    label("Quick Connect…", shortcut: "⌘K")
                }
                .buttonStyle(.borderedProminent)
                Button { model.openLocalShell() } label: {
                    label("Local Shell", shortcut: "⌘L")
                }
                Button { model.openLocalFiles() } label: {
                    label("Files", shortcut: "⇧⌘L")
                }
            }
            .controlSize(.large)
            .frame(width: 210)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func label(_ title: String, shortcut: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(shortcut).font(.callout).opacity(0.75)
        }
    }
}

private struct SFTPConnectionPlaceholder: View {
    let connection: SSHConnection
    let model: AppModel
    let selected: Bool
    @FocusState private var focused: Bool

    private func reconnect() {
        guard !connection.running else { return }
        model.selectTab(connection.id)
        model.reconnect(connection)
    }

    var body: some View {
        VStack(spacing: 12) {
            if connection.running {
                ProgressView().controlSize(.small)
                Text("Connecting SFTP…")
            } else {
                WorkspaceHeading(symbol: "network.slash", title: "Connection closed")
            }
            Text("\(connection.profile.user)@\(PortForward.address(connection.profile.host)):\(String(connection.profile.port))")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if !connection.running {
                if let error = connection.error, !error.isEmpty {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                        .textSelection(.enabled)
                }
                Button(action: reconnect) {
                    HStack(spacing: 8) {
                        Text("Reconnect")
                        Image(systemName: "return").imageScale(.small).accessibilityHidden(true)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.top, 4)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onTapGesture { model.selectTab(connection.id); focused = true }
        .onChange(of: selected, initial: true) { _, value in focused = value }
        .onKeyPress(.return) {
            guard selected, !connection.running else { return .ignored }
            reconnect()
            return .handled
        }
    }
}

private struct ConnectionToolbarButtons: View {
    let connection: SSHConnection
    let reconnect: () -> Void

    var body: some View {
        Button(action: reconnect) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }.help("Reconnect / Restart Shell")
        Button { connection.disconnect(preservingLocalBrowser: true) } label: {
            Image(systemName: "xmark")
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }.disabled(!connection.running).help("Disconnect / Stop Shell")
    }
}
