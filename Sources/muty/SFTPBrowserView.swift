import SwiftUI
import UniformTypeIdentifiers
import Darwin

struct SFTPBrowserView: View {
    let browser: SFTPBrowserModel
    let endpoint: String
    var visible = true
    @ViewState private var visibleOperationID: UUID?
    @ViewState private var statusShownAt: ContinuousClock.Instant?
    var body: some View {
        VStack(spacing: 0) {
            if browser.openEditorCount > 0 {
                HStack {
                    if browser.openEditorCount > 0 {
                        Button("Open Editors (\(browser.openEditorCount))") { browser.activateEditorIfOpen() }
                    }
                    Spacer()
                }.font(.caption).padding(.horizontal, 8).padding(.vertical, 4)
            }
            GeometryReader { geometry in
                    ScrollView(.horizontal) {
                        HSplitView {
                            SFTPFilePane(browser: browser, remote: false, title: browser.leftTitle, visible: visible)
                                .background(SFTPDividerCursor(enabled: visible, startsCentered: browser.localOnly))
                            SFTPFilePane(browser: browser, remote: true, title: browser.localOnly ? browser.rightTitle : endpoint, visible: visible)
                        }
                        .frame(width: max(640, geometry.size.width), height: geometry.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .persistentScrollIndicators()
                }
            SFTPTransfersView(queue: browser.transferQueue, browser: browser)
            if browser.disconnected || (!browser.transferQueue.running && visibleOperationID == browser.operationID && browser.silentOperationID != browser.operationID) {
            Divider()
            HStack(spacing: 10) {
                if browser.disconnected { Text("SSH connection ended").foregroundStyle(.secondary) }
                else if browser.busy || browser.removing {
                    if let progress = browser.progress {
                        Text(progress.name).lineLimit(1).truncationMode(.middle)
                        if let total = progress.total, total > 0 {
                            ProgressView(value: min(Double(progress.bytes) / Double(total), 1)).frame(width: 110)
                            Text(Self.bytes(progress.bytes) + " / " + Self.bytes(total)).monospacedDigit()
                        } else { ProgressView().controlSize(.small) }
                    } else { ProgressView().controlSize(.small); Text(browser.removing ? "Removing… " + browser.removalPath : browser.status).lineLimit(1).truncationMode(.middle) }
                    Spacer(minLength: 4)
                    if browser.canCancelOperation { Button("Cancel") { browser.cancel() } }
                } else { Text(browser.status).foregroundStyle(.secondary); Spacer(minLength: 0) }
            }.font(.system(size: 11)).controlSize(.small).padding(.horizontal, 8).frame(height: 24)
            }
            if browser.skippedRemoteNames > 0 && !browser.disconnected {
                Label("Some files are hidden because their names are not valid UTF-8.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8)
            }
            if let notice = browser.temporaryNotice {
                Label(notice, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = browser.error ?? browser.moveCleanupNotice {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).font(.caption).textSelection(.enabled)
                        .help(browser.blockedEditorPath ?? error)
                    Spacer()
                    if browser.blockedEditorPath != nil {
                        Button("Open Editor") { browser.activateBlockedEditor() }
                    }
                    if browser.moveCleanupNotice != nil {
                        Button("Retry Cleanup") { browser.retryMoveCleanup() }.disabled(!browser.canRetryMoveCleanup)
                        Button("Keep Copy") { browser.keepMoveCopy() }.disabled(browser.busy)
                    } else {
                        Button { browser.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                    }
                }.padding(8).background(Color.orange.opacity(0.1))
            }
        }.onAppear { browser.start() }
        .task(id: browser.busy || browser.removing ? browser.operationID : nil) {
            let operationID = browser.operationID
            if browser.busy || browser.removing {
                visibleOperationID = nil
                statusShownAt = nil
                guard browser.silentOperationID != operationID else { return }
                do { try await Task.sleep(for: .milliseconds(400)) }
                catch { return }
                guard !Task.isCancelled, browser.operationID == operationID, browser.busy || browser.removing else { return }
                statusShownAt = ContinuousClock.now
                visibleOperationID = operationID
            } else {
                if visibleOperationID == operationID, let shownAt = statusShownAt {
                    do { try await ContinuousClock().sleep(until: shownAt.advanced(by: .milliseconds(600))) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                visibleOperationID = nil
                statusShownAt = nil
            }
        }
    }
    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))), countStyle: .file)
    }
}

private struct SFTPBookmarksMenu: View {
    let browser: SFTPBrowserModel
    let remote: Bool
    private let bookmarks = SFTPBookmarks.shared

    private var destinationBookmarks: [SFTPBookmark] {
        guard let destination = browser.bookmarkDestination(remote: remote) else { return [] }
        return (bookmarks.byDestination[destination] ?? []).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    var body: some View {
        Menu("Bookmarks", systemImage: "bookmark") {
            if let error = bookmarks.loadError {
                Text(error)
            } else {
                Button(browser.localOnly || !remote ? "Add Current Folder…" : "Add Current Directories…") {
                    browser.promptForBookmark(remote: remote)
                }
            }
            if !destinationBookmarks.isEmpty {
                Divider()
                ForEach(destinationBookmarks) { bookmark in
                    if browser.localOnly || !remote, bookmark.directoryPath == nil, bookmark.localPath != bookmark.remotePath {
                        Menu(bookmark.name) {
                            Button("Left · " + bookmark.localPath) {
                                browser.openBookmark(bookmark, remote: remote, directoryPath: bookmark.localPath)
                            }
                            Button("Right · " + bookmark.remotePath) {
                                browser.openBookmark(bookmark, remote: remote, directoryPath: bookmark.remotePath)
                            }
                        }
                    } else {
                        Button(bookmark.name) { browser.openBookmark(bookmark, remote: remote) }
                    }
                }
                Menu("Remove Bookmark") {
                    ForEach(destinationBookmarks) { bookmark in
                        Button(bookmark.name, role: .destructive) { browser.removeBookmark(bookmark, remote: remote) }
                    }
                }
            }
        }
        .labelStyle(.iconOnly)
        .panelIconMenu()
        .help("Bookmarks")
        .accessibilityLabel("Bookmarks")
        .disabled(browser.busy || browser.disconnected || (remote ? browser.remotePath : browser.localPath).isEmpty)
    }
}

private struct ShowTransfersButton: View {
    let queue: SFTPTransferQueue
    let show: () -> Void

    var body: some View {
        if !queue.items.isEmpty {
            Button(action: show) {
                Label("Show Transfers", systemImage: "list.bullet")
            }
            .labelStyle(.iconOnly).buttonStyle(PanelIconStyle())
            .help("Show transfers")
        }
    }
}

private struct DirectoryPathField: View {
    let directory: String
    let label: String
    let active: Bool
    let request: UUID
    let activate: () -> Void
    let navigate: (String) -> Void
    let restoreFocus: () -> Void

    @ViewState private var draft = ""
    @ViewState private var editing = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled

    private struct Segment: Identifiable {
        let id: Int
        let name: String
        let path: String
    }

    private var segments: [Segment] {
        // Keep remote paths lexical. Never resolve them against the local filesystem.
        var result: [Segment] = []
        if directory.hasPrefix("/") { result.append(Segment(id: 0, name: "/", path: "/")) }
        for part in directory.split(separator: "/") {
            result.append(Segment(id: result.count, name: String(part),
                                  path: String(directory[..<part.endIndex])))
        }
        return result
    }

    private func edit() {
        guard enabled else { return }
        activate()
        draft = directory
        editing = true
    }

    private func visit(_ path: String) {
        activate()
        editing = false
        if path.utf8.elementsEqual(directory.utf8) { restoreFocus() }
        else { navigate(path) }
    }

    private func segment(_ item: Segment) -> some View {
        Button { visit(item.path) } label: {
            Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 2).frame(minHeight: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
            .foregroundStyle(.secondary).accessibilityHidden(true)
    }

    private func trail(_ items: [Segment], head: Int, tail: Int) -> some View {
        HStack(spacing: 2) {
            ForEach(items.prefix(head)) { item in
                segment(item)
                separator
            }
            if head + tail < items.count {
                Menu {
                    ForEach(items.dropFirst(head).dropLast(tail)) { item in
                        Button { visit(item.path) } label: { Text(verbatim: item.name) }
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Hidden directories")
                separator
            }
            ForEach(items.suffix(tail)) { item in
                if item.id != items.count - tail { separator }
                segment(item)
            }
        }
    }

    var body: some View {
        Group {
            if editing {
                TextField(label, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit { visit(draft) }
                    .onExitCommand { editing = false; restoreFocus() }
                    .onChange(of: focused) { _, value in if !value { editing = false } }
            } else {
                let items = segments
                HStack(spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        trail(items, head: 0, tail: items.count).fixedSize()
                        if items.count > 5 {
                            trail(items, head: 2, tail: 2).fixedSize()
                        }
                        if items.count > 2 {
                            trail(items, head: 1, tail: 1).fixedSize()
                        }
                        trail(items, head: 0, tail: min(1, items.count))
                    }
                    Spacer(minLength: 14)
                }
                .padding(.horizontal, 5)
                .frame(height: 22)
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .contentShape(Rectangle())
                        .onTapGesture { edit() }
                }
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator).allowsHitTesting(false))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
                .accessibilityAction(named: "Edit Path") { edit() }
            }
        }
        .frame(minWidth: 60, maxWidth: .infinity, minHeight: 24, maxHeight: 24)
        .onChange(of: request) { _, _ in if active && !editing { edit() } }
        .onChange(of: active) { _, value in if !value { editing = false } }
        .onChange(of: directory) { _, _ in editing = false }
    }
}

private struct RenameFileKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var renameBrowserItem: (() -> Void)? {
        get { self[RenameFileKey.self] }
        set { self[RenameFileKey.self] = newValue }
    }
}

private struct SFTPFilePane: View {
    static let dragType = "local.muty.sftp-items"
    @Bindable var browser: SFTPBrowserModel
    let remote: Bool
    let title: String
    let visible: Bool
    @ViewState private var isSMBVolume = false
    @ViewState private var propertiesFile: BrowserFile?
    @ViewState private var propertiesAttributes: SFTPAttributes?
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
    @ViewState private var propertiesPrompt = false
    @ViewState private var renaming: BrowserFile?
    @ViewState private var sortOrder = [KeyPathComparator(\BrowserFile.name)]
    @ViewState private var filterVisible = false
    @ViewState private var nameFilter = ""
    @FocusState private var filterFocused: Bool
    @ViewState private var files: [BrowserFile] = []
    @ViewState private var visibleFileCount = 0
    @ViewState private var tableIdentifier = NSUserInterfaceItemIdentifier(UUID().uuidString)
    @ViewState private var creationID: String?
    @ViewState private var creationIsDirectory = false
    @ViewState private var creationName = ""
    @ViewState private var creationError: String?
    @ViewState private var creating = false
    @ViewState private var returnFocusAfterCreation = false
    @ViewState private var revealedCreatedPath: String?
    @ViewState private var typeSearch = ""
    @ViewState private var lastTypedAt: TimeInterval = 0
    @ViewState private var focusTarget: String?
    @ViewState private var directoryFocusRequest: String?
    @ViewState private var focusRequest: UUID?

    private func updateFiles(_ source: [BrowserFile]) {
        let visible = source.filter { browser.showHidden || !$0.name.hasPrefix(".") || $0.path == revealedCreatedPath || $0.id == creationID }
        visibleFileCount = visible.count
        files = visible.filter {
            nameFilter.isEmpty || $0.name.localizedStandardContains(nameFilter) || $0.path == revealedCreatedPath || $0.id == creationID
        }.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            for comparator in sortOrder {
                let result = comparator.compare(lhs, rhs)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
    private var parentEntry: BrowserFile? {
        guard !directory.isEmpty, directory != "/" else { return nil }
        return BrowserFile(name: "..", path: (directory as NSString).deletingLastPathComponent,
                           isDirectory: true, isSymlink: false, size: nil, modified: nil)
    }
    private var rows: [BrowserFile] {
        let draft = renaming == nil ? creationID.map {
            BrowserFile(name: "", path: $0, isDirectory: creationIsDirectory,
                        isSymlink: false, size: nil, modified: nil)
        } : nil
        let missingRename = renaming.flatMap { original in files.contains(where: { $0.id == original.id }) ? nil : original }
        return [parentEntry, draft, missingRename].compactMap { $0 } + files
    }
    private var paneFooter: some View {
        let ids = selection.wrappedValue
        var count = 0
        var total: UInt64? = nil
        var incomplete = false
        if !ids.isEmpty {
            for file in files where ids.contains(file.id) && file.id != creationID {
                count += 1
                guard !file.isDirectory, !file.isSymlink else { continue }
                guard let size = file.size else { incomplete = true; continue }
                let sum = (total ?? 0).addingReportingOverflow(size)
                if sum.overflow { incomplete = true }
                total = sum.partialValue
            }
        }
        var summary = "\(count) selected"
        if let total, !incomplete {
            summary += " · " + (total == 0 ? "0 B" : SFTPBrowserView.bytes(total))
        }
        let available = remote ? (browser.disconnected ? nil : browser.remoteAvailableBytes) : browser.localAvailableBytes
        return HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                Text("\(files.count) of \(visibleFileCount) · \(summary)").fixedSize()
                Text(summary)
            }
            Spacer(minLength: 0)
            if let available {
                Text("\(available == 0 ? "0 B" : SFTPBrowserView.bytes(available)) free").fixedSize()
            }
        }
        .font(.system(size: 10)).foregroundStyle(.primary).lineLimit(1)
    }

    private var selectedFiles: Set<String> { selection.wrappedValue.intersection(Set(files.map(\.id))).subtracting(creationID.map { [$0] } ?? []) }
    private var canCopyToOtherPane: Bool {
        creationID == nil && !browser.busy && !browser.removing && !browser.disconnected && !browser.remotePath.isEmpty && !selectedFiles.isEmpty
    }
    private var canMoveToOtherPane: Bool {
        canCopyToOtherPane && !browser.loadingLocal && browser.moveCleanupNotice == nil
    }
    private var selection: Binding<Set<String>> { remote ? $browser.remoteSelection : $browser.localSelection }
    private var directory: String { remote ? browser.remotePath : browser.localPath }
    private var unavailable: Bool { browser.busy || (!remote && browser.loadingLocal) || (remote && (browser.disconnected || browser.remotePath.isEmpty)) }
    private var navigationUnavailable: Bool { !browser.canBrowse || (!remote && browser.loadingLocal) || (remote && (browser.disconnected || browser.remotePath.isEmpty)) }

    private var propertiesSheet: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Properties")
            if let file = propertiesFile, let attributes = propertiesAttributes {
                ScrollView {
                    VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                            propertyRow("Name", file.name)
                            propertyRow("Location", (file.path as NSString).deletingLastPathComponent)
                            propertyRow("Type", file.isDirectory ? "Folder" : "File")
                            propertyRow("Size", attributes.size.map { SFTPBrowserView.bytes($0) } ?? "Unavailable")
                            propertyRow("Modified", attributes.modified?.formatted(date: .long, time: .standard) ?? "Unavailable")
                            propertyRow("Owner", file.ownerName ?? attributes.owner.map(String.init) ?? "Unavailable")
                            propertyRow("Group", file.groupName ?? attributes.group.map(String.init) ?? "Unavailable")
                        }
                        .settingsGroup()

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
                    }.padding(4)
                }
                .disabled(browser.busy || browser.disconnected)
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                .toggleStyle(.checkbox)
                if !browser.localOnly {
                    Text("Owner and group are read-only on this SFTP connection.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { propertiesPrompt = false }
                    Button("Apply") {
                        if let file = propertiesFile { browser.changePermissions(file, mode: permissions) }
                        propertiesPrompt = false
                    }.disabled(browser.busy || browser.disconnected || UInt32(permissions, radix: 8).map { $0 <= 0o7777 } != true)
                }
            }
        }.padding(SettingsStyle.pageInset).frame(width: 480, height: browser.localOnly ? 530 : 556)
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
    private var fileActions: some View {
        HStack(spacing: 6) {
            Button { newItem(file: true) } label: { Label("New file", systemImage: "doc.badge.plus") }
                .labelStyle(.iconOnly).buttonStyle(PanelIconStyle()).help("New file").disabled(unavailable || !browser.canBrowse)
            Button { newItem(file: false) } label: { Label("New folder", systemImage: "folder.badge.plus") }
                .labelStyle(.iconOnly).buttonStyle(PanelIconStyle()).help("New folder").disabled(unavailable || !browser.canBrowse)
            Divider().frame(height: 16)
            Button("Copy", systemImage: remote ? "arrow.left" : "arrow.right") {
                transfer(selection.wrappedValue)
            }
            .help("Copy selected items to the other pane (F5, or Fn+F5)")
            .disabled(!canCopyToOtherPane)
            Button("Move", systemImage: remote ? "arrow.left" : "arrow.right") {
                browser.moveSelection(remote: remote)
            }
            .help("Move selected items to the other pane (F6, or Fn+F6)")
            .disabled(!canMoveToOtherPane)
            navigationButton("line.3.horizontal.decrease.circle", "Filter names (⌘F)", active: filterVisible) {
                if filterVisible { closeFilter() } else { openFilter() }
            }
            if browser.bookmarkDestination(remote: remote) != nil {
                SFTPBookmarksMenu(browser: browser, remote: remote)
            }
            if remote && browser.transferStatusDismissed {
                ShowTransfersButton(queue: browser.transferQueue) {
                    browser.transferStatusDismissed = false
                }
            }
            if browser.localOnly && !remote {
                Button { browser.showHidden.toggle() } label: {
                    Label("Hidden files", systemImage: browser.showHidden ? "eye" : "eye.slash")
                }
                .labelStyle(.iconOnly).buttonStyle(PanelIconStyle(active: browser.showHidden))
                .help(browser.showHidden ? "Hide hidden files" : "Show hidden files")
                .accessibilityLabel(browser.showHidden ? "Hide hidden files" : "Show hidden files")
            }
        }
        .frame(height: 24)
    }

    private func openFilter() {
        browser.activePaneRemote = remote
        if filterVisible { filterFocused = true }
        filterVisible = true
    }

    private func closeFilter() {
        nameFilter = ""
        filterFocused = false
        filterVisible = false
        browser.activePaneRemote = remote
        focusRequest = UUID()
    }

    private func navigationButton(_ icon: String, _ title: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
        }
        .buttonStyle(PanelIconStyle(active: active))
        .help(title)
        .accessibilityLabel(title)
    }

    private var paneHeading: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(browser.activePaneRemote == remote ? Color.accentColor : Color.clear)
                .frame(width: 3, height: 18)
                .accessibilityHidden(true)
            Text(title).panelTitle()
                .foregroundStyle(browser.activePaneRemote == remote ? Color.accentColor : Color.primary)
                .help(title)
        }
    }

    private var fileTable: some View {
        Table(of: BrowserFile.self, selection: selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { file in
                HStack(spacing: 5) {
                    Image(systemName: file.isSymlink ? "link" : file.isDirectory ? "folder.fill" : "doc")
                        .foregroundStyle(file.isDirectory ? Color.accentColor : Color.secondary)
                    if file.id == creationID {
                        SFTPInlineNameField(text: $creationName, enabled: !creating,
                                            request: focusRequest,
                                            canFocus: { visible && browser.activePaneRemote == remote },
                                            submit: submitCreation, cancel: cancelCreation)
                            .accessibilityLabel(renaming != nil ? "Rename item" : creationIsDirectory ? "New folder name" : "New file name")
                    } else {
                        TruncatedFileName(name: file.name)
                    }
                }
            }.width(min: 110, ideal: 300)
            TableColumn("Size", value: \.sortSize) { file in
                Text(file.id == creationID && renaming == nil ? "" : file.isDirectory ? "—" : file.size.map(SFTPBrowserView.bytes) ?? "—")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.width(min: 55, ideal: 64, max: 80)
            TableColumn("Modified", value: \.sortModified) { file in
                Text(file.id == creationID && renaming == nil ? "" : file.modified?.formatted(date: .numeric, time: .shortened) ?? "—")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.width(min: 95, ideal: 116, max: 132)
        } rows: {
            ForEach(rows) { file in TableRow(file).itemProvider { file.name == ".." || creationID != nil ? nil : drag(file) } }
                .onInsert(of: remote ? [.fileURL] : [UTType(exportedAs: Self.dragType, conformingTo: .data)]) { _, providers in _ = drop(providers) }
        }
    }

    private func openSelection(_ ids: Set<String>) {
        guard creationID == nil, !navigationUnavailable, ids.count == 1, let file = rows.first(where: { ids.contains($0.id) }) else { return }
        if browser.localOnly && file.isSymlink {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &directory) else {
                browser.showUnavailableLink(file.name)
                return
            }
            if directory.boolValue { navigate(file.path) }
            else if !unavailable { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
        } else if file.isDirectory || file.isSymlink { navigate(file.path) }
        else if browser.localOnly && !unavailable { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
        else if !unavailable { if remote { browser.openEditor(file, readOnly: false) } else { browser.openLocalEditor(file, readOnly: false) } }
    }

    var body: some View {
        VStack(spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    paneHeading.frame(minWidth: 48, maxWidth: .infinity, alignment: .leading)
                    fileActions.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 4) {
                    paneHeading
                    ScrollView(.horizontal) {
                        fileActions.fixedSize(horizontal: true, vertical: false)
                    }
                    .scrollIndicators(.hidden)
                    .frame(height: 24)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 6) {
                navigationButton("chevron.left", "Back") {
                    browser.navigateHistory(remote: remote, forward: false)
                }
                .disabled(!browser.canNavigateHistory(remote: remote, forward: false))
                navigationButton("chevron.right", "Forward") {
                    browser.navigateHistory(remote: remote, forward: true)
                }
                .disabled(!browser.canNavigateHistory(remote: remote, forward: true))
                navigationButton("house", "Home directory") { home() }
                if browser.localOnly {
                    locationsMenu
                }
                DirectoryPathField(
                    directory: directory,
                    label: browser.localOnly ? (remote ? "Right directory" : "Left directory") : (remote ? "Remote directory" : "Local directory"),
                    active: visible && browser.activePaneRemote == remote && creationID == nil,
                    request: browser.pathFocusRequest,
                    activate: {
                        browser.activePaneRemote = remote
                        directoryFocusRequest = nil
                        filterFocused = false
                    },
                    navigate: navigate,
                    restoreFocus: { focusRequest = UUID() }
                )
                Menu {
                    ForEach(browser.directoryHistory(remote: remote), id: \.position) { item in
                        Button(item.path) { browser.navigateHistory(remote: remote, position: item.position) }
                    }
                } label: { Image(systemName: "clock.arrow.circlepath") }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Directory history").accessibilityLabel("Directory history")
                .disabled(browser.directoryHistory(remote: remote).isEmpty)
                navigationButton("arrow.clockwise", "Refresh") { navigate(directory) }
                if remote && !browser.localOnly {
                    if browser.rootPrivileges && !browser.sudoEnabled {
                        Label("root", systemImage: "lock.open.fill")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button(browser.sudoEnabled ? "root" : "Sudo", systemImage: browser.sudoEnabled ? "lock.open.fill" : "lock.shield") {
                            browser.toggleSudo()
                        }
                        .buttonStyle(.borderless)
                        .disabled(!browser.canSwitchSudo)
                        .help("Switch SFTP privileges. Close remote editors and finish transfers first.")
                    }
                }
            }.frame(height: 24)
                .disabled(!browser.canBrowse || (remote && browser.disconnected))
            if filterVisible {
                HStack(spacing: 6) {
                    TextField("Filter names", text: $nameFilter)
                        .focused($filterFocused)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Filter names in " + title)
                        .onAppear { filterFocused = true }
                        .onExitCommand { closeFilter() }
                    navigationButton("xmark.circle.fill", "Clear and close filter (Esc)") { closeFilter() }
                }
                .frame(height: 24)
            }
            fileTable
            .scrollIndicators(.visible, axes: .vertical)
            .overlay {
                if files.isEmpty, creationID == nil, renaming == nil, !directory.isEmpty,
                   !browser.busy, (!remote || !browser.disconnected), browser.error == nil,
                   remote || !browser.loadingLocal {
                    VStack(spacing: 8) {
                        Text(!nameFilter.isEmpty ? "No matching files" :
                             (remote ? browser.remoteFiles : browser.localFiles).isEmpty ? "Folder is empty" : "No visible files")
                            .foregroundStyle(.secondary)
                        if !nameFilter.isEmpty {
                            Button("Clear Filter") { nameFilter = "" }
                        }
                    }.padding(12)
                }
            }
            .background(SFTPTableConfiguration(remote: remote, tableIdentifier: tableIdentifier, rowIDs: rows.map(\.id),
                                                focusTarget: focusTarget, focusRequest: focusRequest,
                                                focusTable: creationID == nil,
                                                canFocus: { visible && browser.activePaneRemote == remote },
                                                editActions: [
                "copy:": { guard visible, !navigationUnavailable, creationID == nil, !selectedFiles.isEmpty else { return nil }
                    return { browser.copyFiles(selectedFiles, remote: remote, cut: false) } },
                "cut:": { guard visible, !navigationUnavailable, creationID == nil, !selectedFiles.isEmpty else { return nil }
                    return { browser.copyFiles(selectedFiles, remote: remote, cut: true) } },
                "paste:": { guard visible, !unavailable, creationID == nil, browser.canPasteFiles else { return nil }
                    return { browser.pasteFiles(remote: remote) } },
                "delete:": { guard visible, !unavailable, creationID == nil, !selectedFiles.isEmpty,
                                   !browser.removing, browser.localOnly || remote else { return nil }
                    return {
                        browser.activePaneRemote = remote
                        selection.wrappedValue = selectedFiles
                        browser.removeSelection(remote: remote, permanently: browser.localOnly && isSMBVolume)
                    } }
            ]))
            .background(SessionManagerCommands(active: visible && !navigationUnavailable && creationID == nil,
                fileTableIdentifier: tableIdentifier,
                copy: { browser.copyFiles(selectedFiles, remote: remote, cut: false) },
                cut: { browser.copyFiles(selectedFiles, remote: remote, cut: true) },
                paste: { browser.pasteFiles(remote: remote) },
                properties: remote || browser.localOnly ? openSelectedProperties : nil))
            .contextMenu(forSelectionType: String.self) { selected in
                if creationID == nil {
                    let ids = selected.intersection(Set(files.map(\.id)))
                    Group {
                        if browser.localOnly, let file = files.first(where: { ids.contains($0.id) }), ids.count == 1, !file.isDirectory {
                            Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
                            Menu("Open With") {
                                ForEach(NSWorkspace.shared.urlsForApplications(toOpen: URL(fileURLWithPath: file.path)), id: \.self) { application in
                                    Button(application.deletingPathExtension().lastPathComponent) {
                                        NSWorkspace.shared.open([URL(fileURLWithPath: file.path)], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
                                    }
                                }
                            }
                        }
                        Button("View…") {
                            if let file = files.first(where: { ids.contains($0.id) }) { if remote { browser.openEditor(file, readOnly: true) } else { browser.openLocalEditor(file, readOnly: true) } }
                        }.disabled(ids.count != 1 || navigationUnavailable || files.contains { ids.contains($0.id) && ($0.isDirectory || ($0.isSymlink && !browser.localOnly)) })
                        Button("Edit…") {
                            if let file = files.first(where: { ids.contains($0.id) }) { if remote { browser.openEditor(file, readOnly: false) } else { browser.openLocalEditor(file, readOnly: false) } }
                        }.disabled(ids.count != 1 || unavailable || files.contains { ids.contains($0.id) && ($0.isDirectory || ($0.isSymlink && !browser.localOnly)) })
                        if remote || browser.localOnly {
                        Button("Properties…") {
                            if let file = files.first(where: { ids.contains($0.id) }) {
                                showProperties(file)
                            }
                        }.disabled(ids.count != 1 || navigationUnavailable)
                        }
                        Divider()
                    }
                    Button("Copy") { browser.copyFiles(ids, remote: remote, cut: false) }.disabled(ids.isEmpty || navigationUnavailable)
                    Button("Cut") { browser.copyFiles(ids, remote: remote, cut: true) }.disabled(ids.isEmpty || navigationUnavailable)
                    Button("Paste") { browser.pasteFiles(remote: remote) }.disabled(!browser.canPasteFiles)
                    Divider()
                    Button("Copy to " + browser.copyDestinationTitle(remote: !remote)) { transfer(ids) }
                        .disabled(ids.isEmpty || browser.busy || browser.removing || browser.disconnected || browser.remotePath.isEmpty)
                    Button("New File") { newItem(file: true) }.disabled(unavailable)
                    Button("New Folder") { newItem(file: false) }.disabled(unavailable)
                    Button("Rename") {
                        if let file = files.first(where: { ids.contains($0.id) }) { beginRename(file) }
                    }.disabled(ids.count != 1 || unavailable)
                    if !browser.localOnly || !isSMBVolume {
                        Button(remote && !browser.localOnly ? "Remove…" : "Move to Trash…", role: .destructive) {
                            selection.wrappedValue = ids; browser.removeSelection(remote: remote)
                        }.disabled(ids.isEmpty || unavailable || browser.removing)
                    }
                    if browser.localOnly {
                        Button("Delete Permanently…", role: .destructive) {
                            selection.wrappedValue = ids
                            browser.removeSelection(remote: remote, permanently: true)
                        }.disabled(ids.isEmpty || unavailable || browser.removing)
                    }
                }
            } primaryAction: { openSelection($0) }
            .onKeyPress(keys: [.return]) { press in
                guard press.modifiers.isEmpty, visible, !filterFocused, creationID == nil,
                      !navigationUnavailable, selection.wrappedValue.count == 1,
                      let file = rows.first(where: { selection.wrappedValue.contains($0.id) }) else { return .ignored }
                if file.isSymlink && (browser.localOnly || !remote) {
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
                          isDirectory.boolValue else { return .ignored }
                } else if !file.isDirectory && !file.isSymlink {
                    return .ignored
                }
                navigate(file.path)
                return .handled
            }
            .onKeyPress(keys: [.tab]) { press in
                guard visible, creationID == nil, press.modifiers.isEmpty else { return .ignored }
                browser.switchActivePane()
                return .handled
            }
            .focusedValue(\.renameBrowserItem, renameAction)
            .onKeyPress(phases: .down, action: handleTableKey)
            if let creationError {
                Text(creationError).font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            paneFooter
        }
        .padding(8).frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
        .simultaneousGesture(TapGesture().onEnded { browser.activePaneRemote = remote })
        .onChange(of: nameFilter) { _, _ in
            revealedCreatedPath = nil
            updateFiles(remote ? browser.remoteFiles : browser.localFiles)
            selection.wrappedValue.formIntersection(Set(files.map(\.id) + (creationID.map { [$0] } ?? [])))
        }
        .onChange(of: filterFocused) { _, focused in
            if focused { browser.activePaneRemote = remote; returnFocusAfterCreation = false }
        }
        .onChange(of: browser.paneFocusRequest) { _, _ in
            guard visible, browser.activePaneRemote == remote else { return }
            filterFocused = false
            focusTarget = nil
            if creationID == nil, !navigationUnavailable,
               !rows.contains(where: { selection.wrappedValue.contains($0.id) }),
               let first = rows.first {
                selection.wrappedValue = [first.id]
                focusTarget = first.id
            }
            focusRequest = UUID()
        }
        .onChange(of: browser.filterFocusRequest) { _, _ in
            if visible && browser.activePaneRemote == remote { openFilter() }
        }
        .onChange(of: selection.wrappedValue) { previous, values in
            let createdPath = (try? BrowserFile.join(directory, creationName)).map(BrowserFile.selectionID)
            let createdSelection = values.count == 1 &&
                (values.first == revealedCreatedPath.map(BrowserFile.selectionID) || (creating && values.first == createdPath))
            if !values.isSubset(of: previous), !createdSelection { browser.activePaneRemote = remote }
            if creating, values != Set(creationID.map { [$0] } ?? []), values != Set(createdPath.map { [$0] } ?? []) {
                returnFocusAfterCreation = false
            }
        }
        .onChange(of: browser.activePaneRemote) { _, active in
            if active != remote { returnFocusAfterCreation = false; directoryFocusRequest = nil }
        }
        .onChange(of: visible) { _, value in
            if !value { returnFocusAfterCreation = false }
        }
        .onChange(of: browser.disconnected) { _, value in
            if value && remote { clearCreation() }
        }
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .onDrop(of: remote ? [UTType.fileURL.identifier] : [Self.dragType], isTargeted: nil, perform: drop)
        .controlSize(.small)
        .onChange(of: remote ? browser.remoteFilesRevision : browser.localFilesRevision, initial: true) {
            updateFiles(remote ? browser.remoteFiles : browser.localFiles)
        }
        .onChange(of: browser.showHidden) { _, _ in updateFiles(remote ? browser.remoteFiles : browser.localFiles) }
        .onChange(of: sortOrder) { _, _ in updateFiles(remote ? browser.remoteFiles : browser.localFiles) }
        .onAppear {
            guard visible, browser.activePaneRemote == remote else { return }
            directoryFocusRequest = directory
            DispatchQueue.main.async { restoreDirectoryFocus() }
        }
        .onChange(of: directory) { _, value in
            clearCreation()
            revealedCreatedPath = nil
            guard visible, browser.activePaneRemote == remote, !filterFocused else { return }
            directoryFocusRequest = value
            DispatchQueue.main.async { restoreDirectoryFocus() }
        }
        .onChange(of: navigationUnavailable) { _, unavailable in
            if !unavailable { restoreDirectoryFocus() }
        }
        .task(id: browser.localOnly ? directory : "") {
            let current = directory
            guard browser.localOnly, !current.isEmpty else { isSMBVolume = false; return }
            let isSMB = await Task.detached(priority: .utility) {
                var info = statfs()
                guard statfs(current, &info) == 0 else { return false }
                let capacity = MemoryLayout.size(ofValue: info.f_fstypename)
                return withUnsafePointer(to: &info.f_fstypename) {
                    $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                        String(cString: $0) == "smbfs"
                    }
                }
            }.value
            guard !Task.isCancelled, directory == current else { return }
            isSMBVolume = isSMB
        }
        .task(id: browser.localOnly && visible ? directory : "") {
            let watchedPath = directory
            guard browser.localOnly, visible, !watchedPath.isEmpty else { return }
            await watchDirectory(watchedPath)
        }
        .sheetWithoutAnimation(isPresented: $propertiesPrompt) { propertiesSheet }

    }

    @ViewState private var cloudPlaces: [(name: String, url: URL)] = []
    @ViewState private var diskPlaces: [(name: String, url: URL)] = []
    @ViewState private var locationsRefresh = UUID()

    private var locationsMenu: some View {
        Menu {
            if !cloudPlaces.isEmpty {
                Section("Cloud Storage") {
                    ForEach(cloudPlaces, id: \.url) { location in
                        Button(location.name) { navigate(location.url.path) }
                    }
                }
            }
            if !diskPlaces.isEmpty {
                Section("Disks") {
                    ForEach(diskPlaces, id: \.url) { location in
                        Button(location.name) { navigate(location.url.path) }
                    }
                }
            }
        } label: {
            Image(systemName: "externaldrive")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Locations").accessibilityLabel("Locations")
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            Self.locationsGeneration = UUID()
            locationsRefresh = UUID()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            Self.locationsGeneration = UUID()
            locationsRefresh = UUID()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in
            Self.locationsGeneration = UUID()
            locationsRefresh = UUID()
        }
        .task(id: "\(visible)-\(locationsRefresh)") {
            guard visible else { return }
            repeat {
                let places = await Self.loadLocations()
                guard !Task.isCancelled else { return }
                cloudPlaces = places.0
                diskPlaces = places.1
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
            } while !Task.isCancelled
        }
    }

    private typealias Location = (name: String, url: URL)
    private typealias Locations = (cloud: [Location], disks: [Location])
    @MainActor private static var locationsGeneration = UUID()
    @MainActor private static var locationsLoad: Task<Locations, Never>?

    @MainActor private static func loadLocations() async -> Locations {
        if let locationsLoad { return await locationsLoad.value }
        let load = Task { @MainActor in
            defer { locationsLoad = nil }
            while true {
                let generation = locationsGeneration
                let result = await Task.detached(priority: .utility) {
                    let cloud = cloudLocations()
                    let disks = (FileManager.default.mountedVolumeURLs(
                        includingResourceValuesForKeys: [.volumeLocalizedNameKey], options: [.skipHiddenVolumes]
                    ) ?? []).map { url in
                        let name = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
                        return (name: name ?? url.path, url: url)
                    }
                    return (cloud: cloud, disks: disks)
                }.value
                if generation == locationsGeneration { return result }
            }
        }
        locationsLoad = load
        return await load.value
    }

    nonisolated private static func cloudLocations() -> [(name: String, url: URL)] {
        let manager = FileManager.default
        let library = manager.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        let cloudStorage = library.appendingPathComponent("CloudStorage", isDirectory: true)
        let providers = (try? manager.contentsOfDirectory(
            at: cloudStorage, includingPropertiesForKeys: [.isDirectoryKey, .localizedNameKey], options: [.skipsHiddenFiles]
        )) ?? []
        var locations = providers.compactMap { url -> (name: String, url: URL)? in
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .localizedNameKey]),
                  values.isDirectory == true else { return nil }
            return (values.localizedName ?? url.lastPathComponent, url)
        }
        locations.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let iCloud = library.appendingPathComponent("Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: iCloud.path, isDirectory: &isDirectory), isDirectory.boolValue {
            locations.insert(("iCloud Drive", iCloud), at: 0)
        }
        return locations
    }

    @MainActor private func watchDirectory(_ watchedPath: String) async {
        let descriptor = open(watchedPath, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .global()
        )
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        source.setEventHandler { continuation.yield(()) }
        source.setCancelHandler { close(descriptor) }
        source.activate()
        defer { source.cancel(); continuation.finish() }

        func canRefresh() -> Bool {
            creationID == nil && !browser.busy && !browser.removing &&
                !browser.loadingLocal && !browser.disconnected &&
                (remote ? browser.remotePath : browser.localPath) == watchedPath
        }

        // Reconcile changes between the initial listing and opening the watcher.
        continuation.yield(())
        for await _ in events {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                if canRefresh(),
                   await browser.refreshWatchedDirectory(watchedPath, remote: remote, canApply: canRefresh) { break }
            }
        }
    }

    private func restoreDirectoryFocus() {
        guard directoryFocusRequest == directory, visible, browser.activePaneRemote == remote,
              !navigationUnavailable, !filterFocused, creationID == nil else { return }
        directoryFocusRequest = nil
        updateFiles(remote ? browser.remoteFiles : browser.localFiles)
        let target = rows.first(where: { selection.wrappedValue.contains($0.id) })
            ?? (directory == "/" ? rows.first : parentEntry)
            ?? rows.first
        selection.wrappedValue = Set(target.map { [$0.id] } ?? [])
        focusTarget = target?.id
        focusRequest = UUID()
    }

    private func navigate(_ value: String) { if remote { browser.navigateRemote(value) } else { browser.navigateLocal(value) } }
    private func home() { if remote { browser.goRemoteHome() } else { browser.localHome() } }
    private func newItem(file: Bool) {
        guard !unavailable, !creating else { return }
        clearCreation()
        browser.activePaneRemote = remote
        filterFocused = false
        nameFilter = ""
        revealedCreatedPath = nil
        updateFiles(remote ? browser.remoteFiles : browser.localFiles)
        creationID = "muty-new-" + UUID().uuidString
        creationIsDirectory = !file
        creationName = ""
        creationError = nil
        selection.wrappedValue = Set(creationID.map { [$0] } ?? [])
        focusTarget = creationID
        focusRequest = UUID()
    }
    private var renameAction: (() -> Void)? {
        guard visible, browser.activePaneRemote == remote, !filterFocused,
              creationID == nil, !creating, !unavailable, !browser.removing,
              selection.wrappedValue.count == 1, let id = selection.wrappedValue.first,
              let file = files.first(where: { $0.id == id }) else { return nil }
        return { beginRename(file) }
    }

    private func beginRename(_ file: BrowserFile) {
        guard !unavailable, !creating else { return }
        clearCreation()
        browser.activePaneRemote = remote
        filterFocused = false
        renaming = file
        creationID = file.id
        creationName = file.name
        creationIsDirectory = file.isDirectory
        creationError = nil
        selection.wrappedValue = [file.id]
        focusTarget = file.id
        focusRequest = UUID()
    }
    private func clearCreation() {
        let previous = creationID
        renaming = nil
        creationID = nil; creationName = ""; creationError = nil
        creating = false; returnFocusAfterCreation = false
        focusRequest = nil
        if focusTarget == previous { focusTarget = nil }
        if let previous { selection.wrappedValue.remove(previous) }
    }
    private func cancelCreation() {
        guard !creating else { return }
        let original = renaming
        clearCreation()
        if let original {
            revealedCreatedPath = original.path
            updateFiles(remote ? browser.remoteFiles : browser.localFiles)
            selection.wrappedValue = [original.id]
        }
        focusTarget = original?.id
        focusRequest = UUID()
    }
    private func submitCreation() {
        guard let id = creationID, !creating, !unavailable else { return }
        guard BrowserFile.validName(creationName) else {
            creationError = "Enter a valid name without / or NUL."
            return
        }
        if renaming?.name == creationName { cancelCreation(); return }
        let expectedDirectory = directory
        let requestedName = creationName
        let original = renaming
        let isDirectory = creationIsDirectory
        creating = true; creationError = nil; returnFocusAfterCreation = true
        Task {
            do {
                let created: String
                if let original { created = try await browser.renameItem(original, to: requestedName, remote: remote) }
                else { created = try await browser.createItem(requestedName, directory: isDirectory, remote: remote) }
                guard creationID == id, directory == expectedDirectory, !remote || !browser.disconnected else { return }
                let focus = returnFocusAfterCreation && visible && browser.activePaneRemote == remote && !filterFocused
                clearCreation()
                revealedCreatedPath = created
                updateFiles(remote ? browser.remoteFiles : browser.localFiles)
                let createdID = BrowserFile.selectionID(created)
                selection.wrappedValue = [createdID]
                if focus { focusTarget = createdID; focusRequest = UUID() }
            } catch {
                guard creationID == id, directory == expectedDirectory else { return }
                creating = false
                creationError = error.localizedDescription
                if visible && browser.activePaneRemote == remote { focusTarget = id; focusRequest = UUID() }
            }
        }
    }
    private func showProperties(_ file: BrowserFile) {
        Task {
            do {
                let details = try await browser.properties(file)
                propertiesFile = details.file
                propertiesAttributes = details.attributes
                if let mode = details.attributes.permissions { applyPermissionBits(mode) }
                else { permissions = "" }
                propertiesPrompt = true
            } catch { browser.error = error.localizedDescription }
        }
    }

    private func handleTableKey(_ press: KeyPress) -> KeyPress.Result {
        guard visible, !filterFocused, creationID == nil else { return .ignored }
        let modifiers = press.modifiers.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty, browser.activePaneRemote == remote {
            if press.key == KeyEquivalent(Character(UnicodeScalar(NSF2FunctionKey)!)) {
                renameAction?()
                return .handled
            }
            if press.key == KeyEquivalent(Character(UnicodeScalar(NSF5FunctionKey)!)) {
                if canCopyToOtherPane { transfer(selectedFiles) }
                return .handled
            }
            if press.key == KeyEquivalent(Character(UnicodeScalar(NSF6FunctionKey)!)) {
                if canMoveToOtherPane { browser.moveSelection(remote: remote) }
                return .handled
            }
        }
        let delete = press.key == .delete || press.characters == "\u{7f}" || press.characters == "\u{f728}"
        let filesDelete = browser.localOnly && modifiers == .command && delete
        let sftpDelete = !browser.localOnly && remote && modifiers.isEmpty && delete
        if filesDelete || sftpDelete {
            guard !unavailable, !browser.removing, !selectedFiles.isEmpty else { return .handled }
            browser.activePaneRemote = remote
            selection.wrappedValue = selectedFiles
            browser.removeSelection(remote: remote, permanently: browser.localOnly && isSMBVolume)
            return .handled
        }
        return handleTypeSearch(press)
    }

    private func openSelectedProperties() {
        guard !navigationUnavailable, selectedFiles.count == 1,
              let file = files.first(where: { selectedFiles.contains($0.id) }) else { return }
        browser.activePaneRemote = remote
        showProperties(file)
    }

    private func handleTypeSearch(_ press: KeyPress) -> KeyPress.Result {
        guard visible, !filterFocused, creationID == nil,
              press.modifiers.intersection([.command, .control, .option]).isEmpty,
              !press.characters.isEmpty,
              press.characters.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || CharacterSet.punctuationCharacters.contains($0) }) else { return .ignored }
        let now = ProcessInfo.processInfo.systemUptime
        typeSearch = (now - lastTypedAt < 0.8 ? typeSearch : "") + press.characters
        lastTypedAt = now
        if let match = files.first(where: {
            $0.name.range(of: typeSearch, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }) {
            browser.activePaneRemote = remote
            selection.wrappedValue = [match.id]
            focusTarget = match.id
            focusRequest = UUID()
        }
        return .handled
    }

    private func transfer(_ ids: Set<String>) {
        selection.wrappedValue = ids
        if remote { browser.downloadSelection() } else { browser.uploadSelection() }
    }
    private func drag(_ file: BrowserFile) -> NSItemProvider {
        if !remote { return NSItemProvider(object: URL(fileURLWithPath: file.path) as NSURL) }
        let provider = NSItemProvider(), data = browser.remoteDrag(file)
        provider.registerDataRepresentation(forTypeIdentifier: Self.dragType, visibility: .all) { completion in completion(data, nil); return nil }
        return provider
    }
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard creationID == nil, !browser.busy, remote || !browser.loadingLocal, !browser.disconnected, !browser.remotePath.isEmpty, !providers.isEmpty else { return false }
        let model = browser
        let expectedLocal = browser.localPath, expectedRemote = browser.remotePath
        if remote {
            let batch = SFTPDropBatch(), group = DispatchGroup()
            for provider in providers {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    let url: URL?
                    if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                    else { url = item as? URL }
                    batch.add(url)
                }
            }
            group.notify(queue: .main) { [weak model] in
                guard model?.remotePath == expectedRemote, model?.localPath == expectedLocal else { model?.error = "Directory changed. Drop the files again."; return }
                let value = batch.result()
                if value.failed { model?.error = "Some dropped files could not be read." }
                else { model?.upload(value.urls) }
            }
        } else {
            for provider in providers {
                provider.loadDataRepresentation(forTypeIdentifier: Self.dragType) { [weak model] data, _ in
                    guard let data else { return }
                    DispatchQueue.main.async {
                        guard model?.localPath == expectedLocal, model?.remotePath == expectedRemote else { model?.error = "Directory changed. Drop the files again."; return }
                        model?.acceptRemoteDrag(data)
                    }
                }
            }
        }
        return true
    }
}
private final class SFTPDropBatch: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private var failed = false
    func add(_ url: URL?) {
        lock.lock(); defer { lock.unlock() }
        if let url, url.isFileURL { urls.append(url) } else { failed = true }
    }
    func result() -> (urls: [URL], failed: Bool) { lock.lock(); defer { lock.unlock() }; return (urls, failed) }
}

// Configure the AppKit table backing SwiftUI's Table without replacing its selection or drag handling.
private struct SFTPInlineNameField: NSViewRepresentable {
    @Binding var text: String
    let enabled: Bool
    let request: UUID?
    let canFocus: () -> Bool
    let submit: () -> Void
    let cancel: () -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SFTPInlineNameField
        init(_ parent: SFTPInlineNameField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) { parent.submit(); return true }
            if selector == #selector(NSResponder.cancelOperation(_:)) { parent.cancel(); return true }
            return false
        }
    }
    final class NameField: NSTextField {
        var request: UUID?
        var handledRequest: UUID?
        var canFocus: (() -> Bool)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); focusIfRequested() }
        func focusIfRequested() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, self.isEnabled, let request = self.request,
                      request != self.handledRequest, self.canFocus?() == true,
                      window.isKeyWindow else { return }
                self.handledRequest = request
                window.makeFirstResponder(self)
                self.selectText(nil)
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NameField {
        let field = NameField()
        field.delegate = context.coordinator
        field.isBordered = true; field.bezelStyle = .roundedBezel
        field.isEditable = true; field.isSelectable = true
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        field.placeholderString = "Name"
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: NameField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.isEnabled = enabled
        field.request = request; field.canFocus = canFocus
        field.focusIfRequested()
    }
}

enum SFTPFileTableIdentity {
    static func name(remote: Bool) -> NSTableView.AutosaveName {
        NSTableView.AutosaveName(remote ? "muty-sftp-remote-columns" : "muty-sftp-local-columns")
    }
}

private struct SFTPTableConfiguration: NSViewRepresentable {
    let remote: Bool
    let tableIdentifier: NSUserInterfaceItemIdentifier
    let rowIDs: [String]
    let focusTarget: String?
    let focusRequest: UUID?
    let focusTable: Bool
    let canFocus: () -> Bool
    let editActions: [String: () -> (() -> Void)?]

    func makeNSView(context: Context) -> ConfigurationView {
        let view = ConfigurationView()
        view.autosaveKey = SFTPFileTableIdentity.name(remote: remote)
        view.tableIdentifier = tableIdentifier
        return view
    }

    func updateNSView(_ view: ConfigurationView, context: Context) {
        view.rowIDs = rowIDs; view.focusTarget = focusTarget
        view.focusRequest = focusRequest; view.focusTable = focusTable; view.canFocus = canFocus
        view.editResponder.actions = editActions
        view.configure()
    }

    static func dismantleNSView(_ view: ConfigurationView, coordinator: ()) {
        view.detachEditResponder()
    }

    final class EditResponder: NSResponder, NSUserInterfaceValidations {
        var actions: [String: () -> (() -> Void)?] = [:]
        func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            guard let action = item.action else { return false }
            return actions[NSStringFromSelector(action)]?() != nil
        }
        @objc(copy:) func copyFiles(_ sender: Any?) { actions["copy:"]?()?() }
        @objc(cut:) func cutFiles(_ sender: Any?) { actions["cut:"]?()?() }
        @objc(paste:) func pasteFiles(_ sender: Any?) { actions["paste:"]?()?() }
        @objc(delete:) func deleteFiles(_ sender: Any?) { actions["delete:"]?()?() }
    }

    final class ConfigurationView: NSView {
        let editResponder = EditResponder()
        private weak var editTable: NSTableView?
        var autosaveKey = ""
        var tableIdentifier: NSUserInterfaceItemIdentifier?
        var rowIDs: [String] = []
        var focusTarget: String?
        var focusRequest: UUID?
        var handledFocusRequest: UUID?
        var focusTable = false
        var canFocus: (() -> Bool)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detachEditResponder() }
            else { configure() }
        }

        func detachEditResponder() {
            if editTable?.nextResponder === editResponder {
                editTable?.nextResponder = editResponder.nextResponder
            }
            editResponder.nextResponder = nil
            editTable = nil
        }

        func configure() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                var ancestor = self.superview
                while let current = ancestor {
                    if let table = self.findTable(in: current) {
                        table.enclosingScrollView?.horizontalScrollElasticity = .none
                        table.enclosingScrollView?.verticalScrollElasticity = .none
                        // SwiftUI owns scroller style and geometry; overriding them here
                        // changes the column widths during selection updates.
                        if table.nextResponder !== self.editResponder {
                            self.detachEditResponder()
                            self.editResponder.nextResponder = table.nextResponder
                            table.nextResponder = self.editResponder
                            self.editTable = table
                        }
                        table.identifier = self.tableIdentifier
                        guard table.autosaveName != self.autosaveKey else {
                            self.applyFocus(to: table)
                            return
                        }
                        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
                        for (index, column) in table.tableColumns.enumerated() {
                            column.resizingMask = index == 0 ? [.autoresizingMask, .userResizingMask] : .userResizingMask
                        }
                        table.autosaveName = NSTableView.AutosaveName(self.autosaveKey)
                        table.autosaveTableColumns = true
                        if let header = table.headerView {
                            let handles = SFTPColumnResizeHandles(frame: header.bounds)
                            handles.autoresizingMask = [.width, .height]
                            handles.table = table
                            handles.widthsKey = self.autosaveKey + "-widths"
                            if let widths = UserDefaults.standard.array(forKey: handles.widthsKey) as? [Double], widths.count == table.tableColumns.count {
                                for (column, width) in zip(table.tableColumns, widths) {
                                    column.width = min(column.maxWidth, max(column.minWidth, CGFloat(width)))
                                }
                            }
                            header.addSubview(handles)
                        }
                        table.sizeToFit()
                        self.applyFocus(to: table)
                        return
                    }
                    ancestor = current.superview
                }
            }
        }

        private func applyFocus(to table: NSTableView, attempts: Int = 3) {
            guard let request = focusRequest, request != handledFocusRequest,
                  canFocus?() == true, window?.isKeyWindow == true else { return }
            guard let target = focusTarget else {
                if focusTable {
                    handledFocusRequest = request
                    window?.makeFirstResponder(table)
                }
                return
            }
            guard let row = rowIDs.firstIndex(of: target) else { return }
            guard table.numberOfRows == rowIDs.count else {
                if attempts > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self, weak table] in
                        guard let self, let table else { return }
                        self.applyFocus(to: table, attempts: attempts - 1)
                    }
                }
                return
            }
            handledFocusRequest = request
            table.scrollRowToVisible(row)
            table.layoutSubtreeIfNeeded()
            if focusTable { window?.makeFirstResponder(table) }
        }

        private func findTable(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let table = findTable(in: child) { return table }
            }
            return nil
        }
    }
}

// Leave header clicks to AppKit while making each column boundary easier to grab.
private final class SFTPColumnResizeHandles: NSView {
    weak var table: NSTableView?
    var widthsKey = ""
    private let reach: CGFloat = 7
    private var eventMonitor: Any?
    private var dragIndex: Int?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
        guard window != nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .leftMouseDown {
                let point = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(point), self.boundary(at: point) != nil else { return event }
                self.mouseDown(with: event)
                return self.dragIndex == nil ? event : nil
            }
            guard self.dragIndex != nil else { return event }
            if event.type == .leftMouseDragged { self.mouseDragged(with: event) }
            else { self.mouseUp(with: event) }
            return nil
        }
    }

    deinit { if let eventMonitor { NSEvent.removeMonitor(eventMonitor) } }

    private var dragStartX: CGFloat = 0
    private var dragWidths: (CGFloat, CGFloat) = (0, 0)
    private var resizeTrackingAreas: [NSTrackingArea] = []

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        resizeTrackingAreas.forEach { removeTrackingArea($0) }
        resizeTrackingAreas.removeAll()
        guard let table, let header = table.headerView else { return }
        for index in table.tableColumns.indices.dropLast() {
            let x = header.headerRect(ofColumn: index).maxX
            let rect = NSRect(x: x - reach, y: 0, width: reach * 2, height: bounds.height).intersection(bounds)
            guard !rect.isEmpty else { continue }
            let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow], owner: self)
            addTrackingArea(area)
            resizeTrackingAreas.append(area)
        }
    }

    override func mouseEntered(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    private func boundary(at point: NSPoint) -> CGFloat? {
        guard let table, let header = table.headerView else { return nil }
        return table.tableColumns.indices.dropLast().map { header.headerRect(ofColumn: $0).maxX }
            .filter { abs($0 - point.x) <= reach }.min { abs($0 - point.x) < abs($1 - point.x) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)),
              boundary(at: convert(point, from: superview)) != nil else { return nil }
        return self
    }

    override func resetCursorRects() {
        guard let table, let header = table.headerView else { return }
        for index in table.tableColumns.indices.dropLast() {
            let x = header.headerRect(ofColumn: index).maxX
            addCursorRect(NSRect(x: x - reach, y: 0, width: reach * 2, height: bounds.height), cursor: .resizeLeftRight)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let table, let header = table.headerView else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let x = boundary(at: point),
              let index = table.tableColumns.indices.dropLast().first(where: { header.headerRect(ofColumn: $0).maxX == x }) else { return }
        dragIndex = index
        dragStartX = event.locationInWindow.x
        dragWidths = (table.tableColumns[index].width, table.tableColumns[index + 1].width)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let table, let index = dragIndex else { return }
        let left = table.tableColumns[index], right = table.tableColumns[index + 1]
        let requested = event.locationInWindow.x - dragStartX
        let lower = max(left.minWidth - dragWidths.0, dragWidths.1 - right.maxWidth)
        let upper = min(left.maxWidth - dragWidths.0, dragWidths.1 - right.minWidth)
        let delta = min(upper, max(lower, requested))
        left.width = dragWidths.0 + delta
        right.width = dragWidths.1 - delta
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseUp(with event: NSEvent) {
        guard let table, dragIndex != nil else { return }
        dragIndex = nil
        UserDefaults.standard.set(table.tableColumns.map { Double($0.width) }, forKey: widthsKey)
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
    }

}

private struct TruncatedFileName: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> FileNameField {
        let field = FileNameField(labelWithString: name)
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: FileNameField, context: Context) {
        field.stringValue = name
        field.updateToolTip()
    }

    final class FileNameField: NSTextField {
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
        }

        override func layout() {
            super.layout()
            updateToolTip()
        }

        func updateToolTip() {
            let naturalWidth = (stringValue as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width
            toolTip = naturalWidth > max(0, bounds.width - 4) ? stringValue : nil
        }
    }
}
