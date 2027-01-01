import SwiftUI
import QuickLook
import UniformTypeIdentifiers

struct BrowserIssueRow: View {
    let browser: SFTPBrowserModel
    let issue: BrowserIssue
    var dismiss: (() -> Void)?

    var body: some View {
        let editor = browser.blockedEditorPath(for: issue.message)
        HStack(spacing: 6) {
            IssueLabel(issue.message, isFailure: issue.isFailure)
                .font(.caption).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .help(issue.message)
            Spacer(minLength: 0)
            if let editor {
                Button("Open Editor") { browser.activateBlockedEditor(for: issue.message) }
                    .help(editor)
            }
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Dismiss").accessibilityLabel("Dismiss")
            }
        }.controlSize(.small)
    }
}

struct SFTPBrowserView: View {
    let browser: SFTPBrowserModel
    let endpoint: String
    var visible = true
    var watchDirectories: Bool?
    @ViewState private var previewItem: (file: BrowserFile, localText: TextPreviewContent?)?
    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                    ScrollView(.horizontal) {
                        HSplitView {
                            SFTPFilePane(browser: browser, pane: browser.left, remote: false, title: browser.localOnly ? "Pane 1" : "Local", visible: visible, watchDirectories: watchDirectories ?? visible, previewItem: $previewItem)
                                .id(ObjectIdentifier(browser.left))
                                .background(SFTPDividerCursor(enabled: visible))
                            SFTPFilePane(browser: browser, pane: browser.right, remote: true, title: browser.localOnly ? "Pane 2" : endpoint, visible: visible, watchDirectories: watchDirectories ?? visible, previewItem: $previewItem)
                                .id(ObjectIdentifier(browser.right))
                        }
                        .frame(width: max(640, geometry.size.width), height: geometry.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .persistentScrollIndicators()
                }
            SFTPTransfersView(queue: browser.transferQueue, browser: browser)
        }
        .disabled(previewItem != nil)
        .overlay {
            if let item = previewItem {
                Color.black.opacity(0.25).onTapGesture { previewItem = nil }
                FileTextPreview(file: item.file, localText: item.localText, browser: browser,
                                endpoint: item.localText == nil ? endpoint : "Local") {
                    previewItem = nil
                }
                .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .shadow(radius: 12)
                .padding(16)
            }
        }
        .onChange(of: visible) { _, shown in if !shown { previewItem = nil } }
        .onChange(of: browser.disconnected) { _, disconnected in
            if disconnected, previewItem?.localText == nil { previewItem = nil }
        }
        .onAppear { browser.start() }
    }
    static func freeSpace(_ value: UInt64) -> String {
        guard value >= 1_000_000_000 else { return value == 0 ? "0 B" : bytes(value) }
        let unit: UnitInformationStorage = value >= 1_000_000_000_000 ? .terabytes : .gigabytes
        return Measurement(value: Double(value), unit: UnitInformationStorage.bytes)
            .converted(to: unit)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                    numberFormatStyle: .number.precision(.fractionLength(1))))
    }

    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))), countStyle: .file)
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

private struct PaneNoticeTimeout: ViewModifier {
    let dismiss: () -> Void
    @ViewState private var deadline = ContinuousClock.now.advanced(by: .seconds(3))
    @ViewState private var pausedAt: ContinuousClock.Instant?

    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .onHover { inside in
                if inside { pausedAt = .now }
                else if let pausedAt {
                    deadline += pausedAt.duration(to: .now)
                    self.pausedAt = nil
                }
            }
            .task(id: deadline) {
                do { try await ContinuousClock().sleep(until: deadline) }
                catch { return }
                if pausedAt == nil && !Task.isCancelled { dismiss() }
            }
    }
}

private struct SFTPFilePane: View {
    @ViewState private var spaceRefreshID = UUID()
    static let dragType = "local.muty.sftp-items"
    @Bindable var browser: SFTPBrowserModel
    @Bindable var pane: BrowserPaneState
    let remote: Bool
    let title: String
    let visible: Bool
    let watchDirectories: Bool
    @ViewState private var previewURL: URL?
    @ViewState private var pendingPreview: BrowserFile?
    @Binding var previewItem: (file: BrowserFile, localText: TextPreviewContent?)?
    @ViewState private var visibleOperationID: UUID?
    @ViewState private var dismissedTransferProblem: UUID?
    private var operationID: UUID? { browser.paneOperationID(remote: remote) }
    @ViewState private var smbDirectory: String?
    private var isLocalPane: Bool { browser.localOnly || !remote }
    private var isSMBVolume: Bool { isLocalPane && smbDirectory == directory }
    @ViewState private var properties: FilePropertiesSnapshot?
    @ViewState private var renaming: BrowserFile?
    @FocusState private var filterFocused: Bool
    @ViewState private var files: [BrowserFile] = []
    @ViewState private var visibleFileCount = 0
    @ViewState private var dismissedSkippedNames = false
    @ViewState private var positions = FolderScrollPositions()
    @ViewState private var tableIdentifier = NSUserInterfaceItemIdentifier(UUID().uuidString)
    private struct NewItem: Identifiable {
        let id = UUID().uuidString
        let isDirectory: Bool
    }
    @ViewState private var newItemRequest: NewItem?
    private var creationID: String? { renaming?.id ?? newItemRequest?.id }
    @FocusState private var nameFocused: Bool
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
        let nameFilter = pane.nameFilter, sortOrder = pane.sortOrder
        let visible = source.filter { browser.showHidden || !$0.name.hasPrefix(".") || $0.path == revealedCreatedPath || $0.id == renaming?.id }
        visibleFileCount = visible.count
        files = visible.filter {
            nameFilter.isEmpty || $0.name.localizedStandardContains(nameFilter) || $0.path == revealedCreatedPath || $0.id == renaming?.id
        }.sorted { lhs, rhs in
            if lhs.displaysAsFolder != rhs.displaysAsFolder { return lhs.displaysAsFolder }
            for comparator in sortOrder {
                let result = comparator.compare(lhs, rhs)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
    private var parentEntry: BrowserFile? { currentDirectory.parentEntry }
    private var rows: [BrowserFile] {
        let missingRename = renaming.flatMap { original in files.contains(where: { $0.id == original.id }) ? nil : original }
        return [parentEntry, missingRename].compactMap { $0 } + files
    }
    private func timedIssue(_ issue: BrowserIssue, dismiss: @escaping () -> Void) -> some View {
        BrowserIssueRow(browser: browser, issue: issue, dismiss: dismiss)
            .modifier(PaneNoticeTimeout(dismiss: dismiss))
    }

    private var operationProgress: some View {
        HStack(spacing: 6) {
            if remote && browser.removing {
                ProgressView().controlSize(.mini)
                Text("Removing… " + browser.removalPath).truncationMode(.middle)
            } else if browser.copyingFiles && !browser.canCancelOperation {
                ProgressView().controlSize(.mini)
                Text("Cleaning up…")
            } else if let progress = browser.progress {
                Text(progress.name).truncationMode(.middle).help(progress.name)
                if let total = progress.total, total > 0 {
                    ProgressView(value: min(Double(progress.bytes) / Double(total), 1)).frame(width: 60)
                    Text(SFTPBrowserView.bytes(progress.bytes) + " / " + SFTPBrowserView.bytes(total)).monospacedDigit()
                } else {
                    ProgressView().controlSize(.mini)
                }
            } else {
                ProgressView().controlSize(.mini)
                Text(browser.status)
            }
            Spacer(minLength: 0)
            if browser.canCancelOperation && browser.moveProgress == nil {
                Button("Cancel") { browser.cancel() }.fixedSize()
            }
        }.font(.caption)
    }

    @ViewBuilder private var paneFooter: some View {
        if let operationID, visibleOperationID == operationID {
            operationProgress
        } else if let issue = pane.issue {
            timedIssue(issue) {
                if pane.issue?.id == issue.id { pane.issue = nil }
            }.id(issue.id)
        } else if renaming != nil, let creationError {
            timedIssue(BrowserIssue(creationError)) { self.creationError = nil }.id(creationError)
        } else if !remote, let issue = browser.moveIssue {
            HStack(spacing: 6) {
                BrowserIssueRow(browser: browser, issue: issue)
                Button("Retry Cleanup") { browser.retryMoveCleanup() }.disabled(!browser.canRetryMoveCleanup)
                Button("Keep Copy") { browser.keepMoveCopy() }.disabled(browser.busy)
            }.controlSize(.small)
        } else if remote, let warning = browser.cleanupWarning {
            BrowserIssueRow(browser: browser, issue: BrowserIssue(warning, isFailure: false)) {
                browser.cleanupWarning = nil
            }
        } else if remote && browser.disconnected {
            Text("SSH connection ended").font(.caption).foregroundStyle(.secondary)
        } else if let notice = pane.temporaryNotice {
            Label(notice, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).help(notice)
                .modifier(PaneNoticeTimeout { pane.temporaryNotice = nil }).id(notice)
        } else if remote, let notice = browser.transferQueue.completionNotice {
            Label(notice.message, systemImage: notice.kind == .warning ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.caption).foregroundStyle(notice.kind == .warning ? Color.secondary : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading).help(notice.message)
                .modifier(PaneNoticeTimeout { browser.transferQueue.completionNotice = nil }).id(notice.message)
        } else if remote && browser.skippedRemoteNames > 0 && !dismissedSkippedNames {
            let warning = BrowserIssue("Some files are hidden because their names are not valid UTF-8.", isFailure: false)
            timedIssue(warning) { dismissedSkippedNames = true }.id(browser.skippedRemoteNames)
        } else if remote && !browser.transferStatusDismissed && browser.moveProgress == nil,
                  let problem = browser.transferQueue.firstProblem, problem.id != dismissedTransferProblem {
            let issue = BrowserIssue(problem.error ?? "Some transfers need attention.", isFailure: problem.state == .failed)
            timedIssue(issue) { dismissedTransferProblem = problem.id }.id(problem.id)
        } else {
            paneStatistics
        }
    }

    private var paneStatistics: some View {
        let ids = selection.wrappedValue
        var count = 0
        var total: UInt64? = nil
        var incomplete = false
        if !ids.isEmpty {
            for file in files where ids.contains(file.id) && file.id != renaming?.id {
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
        let available = remote && browser.disconnected ? nil : pane.availableBytes
        return HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                Text("\(files.count) of \(visibleFileCount) · \(summary)").fixedSize()
                Text(summary)
            }
            Spacer(minLength: 0)
            if !remote, browser.openEditorCount > 0 {
                Button { browser.activateEditorIfOpen() } label: {
                    Text("Open Editors (\(browser.openEditorCount))")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 4)
                        .frame(height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Bring the editor window to the front")
            }
            if let available {
                Text("\(SFTPBrowserView.freeSpace(available)) free").fixedSize()
            }
        }
        .font(.system(size: 10)).foregroundStyle(.primary).lineLimit(1)
    }

    private var selectedFiles: Set<String> { selection.wrappedValue.intersection(Set(files.map(\.id))).subtracting(renaming.map { [$0.id] } ?? []) }
    private var canCopyToOtherPane: Bool {
        creationID == nil && !browser.busy && !browser.removing && !browser.disconnected && !browser.remotePath.isEmpty && !selectedFiles.isEmpty
    }
    private var canMoveToOtherPane: Bool {
        canCopyToOtherPane && !browser.loadingLocal && browser.moveCleanupNotice == nil
    }
    private var selection: Binding<Set<String>> { $pane.selection }
    private var currentDirectory: BrowserDirectory { pane.directory }
    private var directory: String { currentDirectory.logicalPath }
    private var watchedDirectory: String {
        guard watchDirectories, isLocalPane else { return "" }
        if browser.copyingFiles && (isSMBVolume || browser.transferQueue.paused) { return "" }
        return currentDirectory.canonicalPath
    }
    private var unavailable: Bool { browser.busy || (!remote && browser.loadingLocal) || (remote && (browser.disconnected || browser.remotePath.isEmpty)) }
    private var navigationUnavailable: Bool { !browser.canBrowse || (!remote && browser.loadingLocal) || (remote && (browser.disconnected || browser.remotePath.isEmpty)) }

    private var copyAction: String { browser.copyAction(fromRemote: remote) }
    private var transferArrow: String { remote ? "arrow.left" : "arrow.right" }

    private var fileActions: some View {
        HStack(spacing: 6) {
            Button { newItem(file: true) } label: { Label("New file", systemImage: "doc.badge.plus") }
                .labelStyle(.iconOnly).buttonStyle(PanelIconStyle()).help("New file (⌥⌘N)").disabled(unavailable || !browser.canBrowse)
            Button { newItem(file: false) } label: { Label("New folder", systemImage: "folder.badge.plus") }
                .labelStyle(.iconOnly).buttonStyle(PanelIconStyle()).help("New folder (⌘⇧N)").disabled(unavailable || !browser.canBrowse)
            Divider().frame(height: 16)
            Button(copyAction, systemImage: transferArrow) {
                transfer(selection.wrappedValue)
            }
            .help(copyAction + " selected items (F5, or Fn+F5)")
            .disabled(!canCopyToOtherPane)
            Button("Move", systemImage: transferArrow) {
                browser.moveSelection(remote: remote)
            }
            .help("Move selected items (F6, or Fn+F6)")
            .disabled(!canMoveToOtherPane)
            if browser.bookmarkDestination(remote: remote) != nil {
                SFTPBookmarksMenu(browser: browser, remote: remote)
            }
            if remote && browser.transferStatusDismissed {
                ShowTransfersButton(queue: browser.transferQueue) {
                    browser.transferStatusDismissed = false
                }
            }
        }
        .frame(height: 24)
    }

    @ViewBuilder private var directoryMenu: some View {
        Group {
            Button("Back") { performFileAction(.back) }
                .keyboardShortcut("[")
                .disabled(!browser.canNavigateHistory(remote: remote, forward: false))
            Button("Forward") { performFileAction(.forward) }
                .keyboardShortcut("]")
                .disabled(!browser.canNavigateHistory(remote: remote, forward: true))
            Button("Parent Folder") { performFileAction(.parent) }
                .keyboardShortcut(.upArrow, modifiers: .option)
                .disabled(parentEntry == nil)
            Button("Go to Folder…") { performFileAction(.goToFolder) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Button("Refresh") { performFileAction(.refresh) }
                .keyboardShortcut("r")
        }
        .disabled(navigationUnavailable)
        Divider()
        Button("New File") { newItem(file: true) }.disabled(unavailable)
            .keyboardShortcut("n", modifiers: [.command, .option])
        Button("New Folder") { newItem(file: false) }.disabled(unavailable)
            .keyboardShortcut("n", modifiers: [.command, .shift])
        Button("Paste") { browser.pasteFiles(remote: remote) }.disabled(!browser.canPasteFiles)
            .keyboardShortcut("v")
        Button("Copy Path") { copyPaths([]) }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(directory.isEmpty)
        if browser.localOnly {
            Button("Open in Local Shell") { browser.openLocalShell(in: directory) }
                .disabled(navigationUnavailable || directory.isEmpty)
        }
    }

    @ViewBuilder private func itemMenu(_ ids: Set<String>) -> some View {
        if ids.count == 1, let file = files.first(where: { ids.contains($0.id) }) {
            if browser.localOnly && file.displaysAsFolder {
                Button("Open in Local Shell") { browser.openLocalShell(in: file.path) }
                    .disabled(navigationUnavailable)
            } else if browser.localOnly || file.displaysAsFolder {
                Button("Open") { openSelection(ids) }
                    .keyboardShortcut(.downArrow, modifiers: .option)
                    .disabled(navigationUnavailable || (!file.displaysAsFolder && unavailable))
            }
            if !file.displaysAsFolder && (!file.isSymlink || file.linkTarget == .file) {
                Button("Quick Look") { preview(file) }
                    .keyboardShortcut(.space, modifiers: [])
            }
            if browser.localOnly && !file.displaysAsFolder && (!file.isSymlink || file.linkTarget == .file) {
                Menu("Open With") {
                    ForEach(NSWorkspace.shared.urlsForApplications(toOpen: URL(fileURLWithPath: file.path)), id: \.self) { application in
                        Button(application.deletingPathExtension().lastPathComponent) {
                            openLocalFile(file, with: application)
                        }
                    }
                }
            }
            if !file.displaysAsFolder {
                let remoteLink = remote && !browser.localOnly && file.isSymlink
                let unresolved = file.isSymlink && file.linkTarget == nil
                Button("Edit…") {
                    if remote { browser.openEditor(file, readOnly: false) }
                    else { browser.openLocalEditor(file, readOnly: false) }
                }.disabled(unavailable || unresolved || remoteLink)
            }
            Button("Properties…") { showProperties(file) }
                .keyboardShortcut("i").disabled(navigationUnavailable)
            Divider()
        }
        Button("Copy") { browser.copyFiles(ids, remote: remote, cut: false) }.disabled(navigationUnavailable)
            .keyboardShortcut("c")
        Button("Copy Path") { copyPaths(ids) }
            .keyboardShortcut("c", modifiers: [.command, .option])
        Button("Cut") { browser.copyFiles(ids, remote: remote, cut: true) }.disabled(navigationUnavailable)
            .keyboardShortcut("x")
        Divider()
        Button(copyAction, systemImage: transferArrow) { transfer(ids) }
            .disabled(browser.busy || browser.removing || browser.disconnected || browser.remotePath.isEmpty)
            .keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF5FunctionKey)!)), modifiers: [])
        Button("Move", systemImage: transferArrow) {
            selection.wrappedValue = ids
            browser.moveSelection(remote: remote)
        }
        .keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF6FunctionKey)!)), modifiers: [])
        .disabled(unavailable || browser.loadingLocal || browser.removing || browser.disconnected || browser.remotePath.isEmpty || browser.moveCleanupNotice != nil)
        Divider()
        Button("Rename") {
            if let file = files.first(where: { ids.contains($0.id) }) { beginRename(file) }
        }.keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF2FunctionKey)!)), modifiers: [])
            .disabled(ids.count != 1 || unavailable)
        if !isSMBVolume {
            Button(remote && !browser.localOnly ? "Remove…" : "Move to Trash…", role: .destructive) {
                selection.wrappedValue = ids; browser.removeSelection(remote: remote)
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(unavailable || browser.removing)
        }
        if isLocalPane {
            Button("Delete Permanently…", role: .destructive) {
                selection.wrappedValue = ids
                browser.removeSelection(remote: remote, permanently: true)
            }
            .keyboardShortcut(.delete, modifiers: [.command, .shift])
            .disabled(unavailable || browser.removing)
        }
    }

    private func preview(_ file: BrowserFile) {
        guard previewItem == nil else { return }
        if previewURL != nil { previewURL = nil; return }
        if isLocalPane {
            pendingPreview = pendingPreview == file ? nil : file
        } else {
            previewItem = (file, nil)
        }
    }

    private func openFilter() {
        browser.activePaneRemote = remote
        if pane.filterVisible { filterFocused = true }
        pane.filterVisible = true
    }

    private func closeFilter() {
        pane.nameFilter = ""
        filterFocused = false
        pane.filterVisible = false
        browser.activePaneRemote = remote
        focusRequest = UUID()
    }

    private func navigationButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
        }
        .buttonStyle(PanelIconStyle())
        .help(title)
        .accessibilityLabel(title)
    }

    private var scrollingActions: some View {
        ScrollView(.horizontal) {
            fileActions.fixedSize(horizontal: true, vertical: false)
        }
        .scrollIndicators(.hidden)
        .frame(height: 24)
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

    private func fileIcon(_ file: BrowserFile) -> some View {
        let unresolved = file.isSymlink && file.linkTarget == nil
        return Image(systemName: unresolved ? "link" : file.displaysAsFolder ? "folder.fill" : "doc")
            .foregroundStyle(file.displaysAsFolder ? Color.accentColor : Color.secondary)
            .overlay(alignment: .bottomLeading) {
                if file.linkTarget != nil {
                    Image(systemName: "arrow.up.right.circle.fill")
                        .font(.system(size: 9, weight: .bold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .white)
                        .offset(x: -2, y: 1)
                        .accessibilityLabel("Symbolic link")
                }
            }
    }

    private var fileTable: some View {
        Table(of: BrowserFile.self, selection: selection, sortOrder: $pane.sortOrder) {
            TableColumn("Name", value: \.name) { file in
                HStack(spacing: 5) {
                    fileIcon(file)
                    if file.id == renaming?.id {
                        SFTPInlineNameField(text: $creationName, enabled: !creating,
                                            request: focusRequest,
                                            canFocus: { visible && browser.activePaneRemote == remote },
                                            submit: submitCreation, cancel: cancelCreation)
                            .background(OutsideClickObserver(active: visible && !creating) { eventNumber in
                                // Ignore temporary window deactivation while the Rename menu closes.
                                if eventNumber >= 0 { dismissRename() }
                            })
                            .onChange(of: creationName) { creationError = nil }
                            .accessibilityLabel("Rename item")
                    } else {
                        TruncatedFileName(name: file.name)
                    }
                }
            }.width(min: 110, ideal: 300)
            TableColumn("Size", value: \.sortSize) { file in
                Text(file.displaysAsFolder ? "—" : file.size.map(SFTPBrowserView.bytes) ?? "—")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.width(min: 55, ideal: 64, max: 80)
            TableColumn("Modified", value: \.sortModified) { file in
                Text(file.modified?.formatted(date: .numeric, time: .shortened) ?? "—")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.width(min: 95, ideal: 116, max: 132)
        } rows: {
            ForEach(rows) { file in TableRow(file).itemProvider { file.name == ".." || creationID != nil ? nil : drag(file) } }
                .onInsert(of: remote ? [.fileURL] : [UTType(exportedAs: Self.dragType, conformingTo: .data)]) { _, providers in _ = drop(providers) }
        }
    }

    private func openLocalFile(_ file: BrowserFile, with application: URL? = nil) {
        let url = URL(fileURLWithPath: file.path)
        let source = pane
        source.issue = nil
        if let application {
            NSWorkspace.shared.open([url], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                DispatchQueue.main.async { source.report(error) }
            }
        } else if !NSWorkspace.shared.open(url) {
            source.issue = BrowserIssue("Couldn’t open “" + file.name + "”.")
        }
    }

    private func openSelection(_ ids: Set<String>) {
        guard creationID == nil, !navigationUnavailable, ids.count == 1, let file = rows.first(where: { ids.contains($0.id) }) else { return }
        if (browser.localOnly || !remote) && file.isSymlink {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &directory) else {
                pane.showUnavailableLink(file.name)
                return
            }
            if directory.boolValue { enterDirectory(file) }
            else if !unavailable {
                if browser.localOnly { openLocalFile(file) }
                else { browser.openLocalEditor(file, readOnly: false) }
            }
        } else if file.linkTarget == .file { browser.previewRemoteLink(file) }
        else if file.isDirectory || file.isSymlink { enterDirectory(file) }
        else if browser.localOnly && !unavailable { openLocalFile(file) }
        else if !unavailable { if remote { browser.openEditor(file, readOnly: false) } else { browser.openLocalEditor(file, readOnly: false) } }
    }

    var body: some View {
        VStack(spacing: 7) {
            if browser.localOnly {
                HStack(spacing: 8) {
                    BrowserLocationsMenu(directory: directory, visible: visible, active: browser.activePaneRemote == remote,
                                         isSMBVolume: isSMBVolume, navigate: { navigate($0) })
                        .disabled(!browser.canBrowse || (remote && browser.disconnected))
                    Spacer(minLength: 0)
                    ViewThatFits(in: .horizontal) {
                        fileActions.fixedSize(horizontal: true, vertical: false)
                        scrollingActions
                    }
                    .layoutPriority(1)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        paneHeading.frame(minWidth: 48, maxWidth: .infinity, alignment: .leading)
                        fileActions.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        paneHeading
                        scrollingActions
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack(spacing: 6) {
                navigationButton("chevron.left", "Back (⌘[)") {
                    browser.navigateHistory(remote: remote, forward: false)
                }
                .disabled(!browser.canNavigateHistory(remote: remote, forward: false))
                navigationButton("chevron.right", "Forward (⌘])") {
                    browser.navigateHistory(remote: remote, forward: true)
                }
                .disabled(!browser.canNavigateHistory(remote: remote, forward: true))
                navigationButton("house", "Home directory") { home() }
                DirectoryPathField(
                    local: !remote || browser.localOnly,
                    completions: { parent, prefix in
                        try await browser.directoryCompletions(parent: parent, prefix: prefix, remote: remote)
                    },
                    directory: directory, retryPath: pane.issue?.retryPath,
                    label: browser.localOnly ? title + " directory" : (remote ? "Remote directory" : "Local directory"),
                    active: visible && browser.activePaneRemote == remote && creationID == nil,
                    highlightPane: browser.localOnly && visible && browser.activePaneRemote == remote,
                    request: browser.pathFocusRequest,
                    activate: {
                        browser.activePaneRemote = remote
                        directoryFocusRequest = nil
                        filterFocused = false
                    },
                    navigate: navigate,
                    restoreFocus: {
                        if pane.issue?.retryPath != nil { pane.issue = nil }
                        focusRequest = UUID()
                    }
                )
                Menu {
                    ForEach(browser.directoryHistory(remote: remote), id: \.position) { item in
                        Button(item.path) { browser.navigateHistory(remote: remote, position: item.position) }
                    }
                } label: { Image(systemName: "clock.arrow.circlepath") }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Directory history").accessibilityLabel("Directory history")
                .disabled(browser.directoryHistory(remote: remote).isEmpty)
                navigationButton("arrow.clockwise", "Refresh (⌘R)") { navigate(directory) }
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
            if pane.filterVisible {
                HStack(spacing: 6) {
                    TextField("Filter names", text: $pane.nameFilter)
                        .focused($filterFocused)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Filter names in " + title)
                        .onAppear { if visible && browser.activePaneRemote == remote { filterFocused = true } }
                        .onExitCommand { closeFilter() }
                    navigationButton("xmark.circle.fill", "Clear and close filter (Esc)") { closeFilter() }
                }
                .frame(height: 24)
            }
            fileTable
            .scrollIndicators(.visible, axes: .vertical)
            .overlay {
                if files.isEmpty, creationID == nil, !directory.isEmpty,
                   !browser.busy, (!remote || !browser.disconnected), pane.issue == nil,
                   remote || !browser.loadingLocal {
                    VStack(spacing: 8) {
                        Text(!pane.nameFilter.isEmpty ? "No matching files" :
                             pane.files.isEmpty ? "Folder is empty" : "No visible files")
                            .foregroundStyle(.secondary)
                        if !pane.nameFilter.isEmpty {
                            Button("Clear Filter") { pane.nameFilter = "" }
                        }
                    }.padding(12).contextMenu { directoryMenu }
                }
            }
            .background(SFTPTableConfiguration(positions: positions, remote: remote, tableIdentifier: tableIdentifier, rowIDs: rows.map(\.id),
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
                                   !browser.removing, !isSMBVolume else { return nil }
                    return {
                        browser.activePaneRemote = remote
                        selection.wrappedValue = selectedFiles
                        browser.removeSelection(remote: remote)
                    } }
            ]))
            .background(SessionManagerCommands(active: visible && !navigationUnavailable && creationID == nil,
                fileTableIdentifier: tableIdentifier,
                copy: { browser.copyFiles(selectedFiles, remote: remote, cut: false) },
                cut: { browser.copyFiles(selectedFiles, remote: remote, cut: true) },
                paste: { browser.pasteFiles(remote: remote) },
                filterFocused: filterFocused, fileAction: performFileAction,
                properties: openSelectedProperties))
            .quickLookPreview($previewURL)
            .task(id: pendingPreview) {
                guard let file = pendingPreview else { return }
                let text = await FileTextPreview.readLocal(file)
                guard !Task.isCancelled, pendingPreview == file else { return }
                pendingPreview = nil
                guard visible, previewItem == nil else { return }
                if let text { previewItem = (file, text) }
                else { previewURL = URL(fileURLWithPath: file.path) }
            }
            .contextMenu(forSelectionType: String.self) { selected in
                if creationID == nil {
                    let ids = selected.intersection(Set(files.map(\.id)))
                    if ids.isEmpty {
                        directoryMenu
                    } else {
                        itemMenu(ids)
                    }
                }
            } primaryAction: { openSelection($0) }
            .onKeyPress(keys: [.return]) { press in
                guard press.modifiers.isEmpty, visible, !filterFocused, creationID == nil,
                      !navigationUnavailable, selection.wrappedValue.count == 1,
                      let file = rows.first(where: { selection.wrappedValue.contains($0.id) }) else { return .ignored }
                if remote && !browser.localOnly && file.linkTarget == .file {
                    browser.previewRemoteLink(file)
                    return .handled
                }
                if file.isSymlink && (browser.localOnly || !remote) {
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
                          isDirectory.boolValue else { return .ignored }
                } else if !file.isDirectory && !file.isSymlink {
                    return .ignored
                }
                enterDirectory(file)
                return .handled
            }
            .onKeyPress(keys: [.tab]) { press in
                guard visible, creationID == nil, press.modifiers.isEmpty else { return .ignored }
                browser.switchActivePane()
                return .handled
            }
            .onKeyPress(phases: .down, action: handleTableKey)
            paneFooter
                .lineLimit(1)
                .buttonStyle(.borderless)
                .frame(height: 16)
                .contentShape(Rectangle())
                .contextMenu { if creationID == nil { directoryMenu } }
        }
        .padding(8).frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: browser.transferQueue.running) { _, running in
            if running { dismissedTransferProblem = nil }
        }
        .task(id: operationID) {
            visibleOperationID = nil
            guard let operationID else { return }
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
            if !Task.isCancelled { visibleOperationID = operationID }
        }
        .simultaneousGesture(TapGesture().onEnded { browser.activePaneRemote = remote })
        .onChange(of: creationID != nil || previewItem != nil || previewURL != nil, initial: true) { _, blocked in
            pane.blocksPaneCommands = blocked
        }
        .onDisappear { pane.blocksPaneCommands = false }
        .onChange(of: pane.nameFilter) { _, _ in
            revealedCreatedPath = nil
            updateFiles(pane.files)
            selection.wrappedValue.formIntersection(Set(files.map(\.id) + (renaming.map { [$0.id] } ?? [])))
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
            if visible && previewItem == nil && browser.activePaneRemote == remote { openFilter() }
        }
        .onChange(of: selection.wrappedValue) { previous, values in
            pendingPreview = nil
            if creating {
                let target = try? BrowserFile.join(currentDirectory.canonicalPath, creationName)
                if values.count == 1, values.first == target.map(BrowserFile.selectionID) { return }
                if values != Set(renaming.map { [$0.id] } ?? []) { returnFocusAfterCreation = false }
            }
            if values.count == 1, values.first == revealedCreatedPath.map(BrowserFile.selectionID) { return }
            if !values.isSubset(of: previous) { browser.activePaneRemote = remote }
        }
        .onChange(of: browser.activePaneRemote) { _, active in
            if active != remote {
                dismissRename()
                pendingPreview = nil; returnFocusAfterCreation = false; directoryFocusRequest = nil
            }
        }
        .onChange(of: visible) { _, value in
            if !value {
                dismissRename()
                returnFocusAfterCreation = false
                previewURL = nil
                pendingPreview = nil
            } else if browser.activePaneRemote == remote, !filterFocused, creationID == nil {
                // A background startup tab may have missed its initial focus request.
                focusTarget = nil
                focusRequest = UUID()
            }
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
        .onChange(of: previewItem == nil) { _, closed in
            guard closed, visible, browser.activePaneRemote == remote else { return }
            focusTarget = nil
            focusRequest = UUID()
        }
        .onChange(of: pane.filesRevision, initial: true) {
            updateFiles(pane.files)
        }
        .onChange(of: browser.showHidden) { _, _ in updateFiles(pane.files) }
        .onChange(of: pane.sortOrder) { _, _ in updateFiles(pane.files) }
        .onAppear {
            guard visible, browser.activePaneRemote == remote else { return }
            directoryFocusRequest = directory
            DispatchQueue.main.async { restoreDirectoryFocus() }
        }
        .onChange(of: browser.skippedRemoteNames) { dismissedSkippedNames = false }
        .onChange(of: directory) { _, value in
            dismissedSkippedNames = false
            pendingPreview = nil
            clearCreation()
            revealedCreatedPath = nil
            guard visible, browser.activePaneRemote == remote, !filterFocused else { return }
            directoryFocusRequest = value
            DispatchQueue.main.async { restoreDirectoryFocus() }
        }
        .onChange(of: navigationUnavailable) { _, unavailable in
            if !unavailable { restoreDirectoryFocus() }
        }
        .task(id: isLocalPane ? directory : "") {
            let current = directory
            guard isLocalPane, !current.isEmpty else { smbDirectory = nil; return }
            let isSMB = await BrowserLocationsMenu.isSMB(current)
            guard !Task.isCancelled, directory == current else { return }
            smbDirectory = isSMB ? current : nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if watchDirectories { spaceRefreshID = UUID() }
        }
        .task(id: watchDirectories ? spaceRefreshID : nil) {
            guard watchDirectories else { return }
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            await browser.refreshAvailableBytes(for: pane)
        }
        .task(id: watchedDirectory) {
            let watchedPath = watchedDirectory
            guard !watchedPath.isEmpty else { return }
            await pane.watcher.watch(watchedPath) {
                @MainActor func canRefresh() -> Bool {
                    creationID == nil && browser.canBrowse && !browser.removing && !browser.disconnected &&
                        !(remote ? browser.loadingCopyDirectory : browser.loadingLocal) &&
                        currentDirectory.canonicalPath == watchedPath
                }
                guard canRefresh() else { return false }
                return await browser.refreshWatchedDirectory(watchedPath, remote: remote, canApply: canRefresh)
            }
        }
        .sheetWithoutAnimation(item: $newItemRequest) { request in
            creationDialog(request)
        }
        .sheetWithoutAnimation(item: $properties) { item in
            SFTPFileProperties(browser: browser, remote: remote, directory: item.directory, file: item.file, attributes: item.attributes, target: item.target)
        }
    }

    private func restoreDirectoryFocus() {
        guard directoryFocusRequest == directory, visible, browser.activePaneRemote == remote,
              !navigationUnavailable, !filterFocused, creationID == nil else { return }
        directoryFocusRequest = nil
        updateFiles(pane.files)
        let target = rows.first(where: { selection.wrappedValue.contains($0.id) })
            ?? (directory == "/" ? rows.first : parentEntry)
            ?? rows.first
        if let target, !selection.wrappedValue.contains(target.id) {
            selection.wrappedValue = [target.id]
        }
        let request = UUID()
        if let target, target.name != ".." { positions.restore(target.id, request: request) }
        focusTarget = target?.id
        focusRequest = request
    }

    private func enterDirectory(_ file: BrowserFile) {
        if file.name != "..", let row = rows.firstIndex(where: { $0.id == file.id }) {
            positions.remember(file.id, row: row)
        }
        if remote && !browser.localOnly {
            if file.name == ".." { browser.remoteUp() }
            else { browser.enterRemoteDirectory(file) }
        } else {
            navigate(file.path)
        }
    }

    private func navigate(_ value: String, typed: Bool = false) {
        if typed { pane.issue = nil }
        if remote { browser.navigateRemote(value, typed: typed) }
        else { browser.navigateLocal(value, typed: typed) }
    }
    private func home() { if remote { browser.goRemoteHome() } else { browser.localHome() } }
    private func newItem(file: Bool) {
        guard !unavailable, !creating else { return }
        clearCreation()
        browser.activePaneRemote = remote
        filterFocused = false
        newItemRequest = NewItem(isDirectory: !file)
    }

    private func creationDialog(_ request: NewItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.isDirectory ? "New Folder" : "New File").font(.headline)
            TextField("Name", text: $creationName)
                .textFieldStyle(.roundedBorder)
                .dialogTabStop($nameFocused)
                .disabled(creating)
                .onChange(of: creationName) { creationError = nil }
            if let creationError {
                IssueLabel(creationError)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !creationName.isEmpty && !BrowserFile.validName(creationName) {
                Text("Choose a name other than . or .. without / or NUL.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancelCreation).dialogTabStop()
                    .keyboardShortcut(.cancelAction)
                    .disabled(creating)
                Button("Create", action: submitCreation).dialogTabStop()
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating || unavailable || !BrowserFile.validName(creationName))
            }
        }
        .controlSize(.regular)
        .padding(20)
        .frame(width: 400)
        .interactiveDismissDisabled()
        .onAppear { nameFocused = true }
    }

    private var renameAction: (() -> Void)? {
        guard visible, browser.activePaneRemote == remote, !filterFocused,
              creationID == nil, !unavailable, !browser.removing,
              selection.wrappedValue.count == 1, let id = selection.wrappedValue.first,
              let file = files.first(where: { $0.id == id }) else { return nil }
        return { beginRename(file) }
    }

    private func beginRename(_ file: BrowserFile) {
        guard !unavailable, !creating else { return }
        clearCreation()
        browser.activePaneRemote = remote
        filterFocused = false
        pane.issue = nil
        renaming = file
        creationName = file.name
        selection.wrappedValue = [file.id]
        focusTarget = file.id
        focusRequest = UUID()
    }
    private func dismissRename() {
        guard renaming != nil, !creating else { return }
        clearCreation(keepSelection: true)
    }

    private func clearCreation(keepSelection: Bool = false) {
        let previous = renaming?.id
        renaming = nil
        newItemRequest = nil; creationName = ""; creationError = nil
        creating = false; returnFocusAfterCreation = false
        focusRequest = nil
        if focusTarget == previous { focusTarget = nil }
        if let previous, !keepSelection { selection.wrappedValue.remove(previous) }
    }
    private func cancelCreation() {
        guard !creating else { return }
        let path = renaming?.path
        clearCreation()
        if let path { revealItem(path, focus: true) }
        else { focusTarget = nil; focusRequest = UUID() }
    }

    private func revealItem(_ path: String, focus: Bool) {
        revealedCreatedPath = path
        updateFiles(pane.files)
        let id = BrowserFile.selectionID(path)
        selection.wrappedValue = [id]
        if focus { focusTarget = id; focusRequest = UUID() }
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
        let isDirectory = newItemRequest?.isDirectory == true
        creating = true; creationError = nil; returnFocusAfterCreation = true
        Task {
            do {
                let created: String
                if let original { created = try await browser.renameItem(original, to: requestedName, remote: remote) }
                else { created = try await browser.createItem(requestedName, directory: isDirectory, remote: remote) }
                guard creationID == id, directory == expectedDirectory, !remote || !browser.disconnected else { return }
                let focus = returnFocusAfterCreation && visible && browser.activePaneRemote == remote && !filterFocused
                clearCreation()
                revealItem(created, focus: focus)
            } catch {
                guard creationID == id, directory == expectedDirectory else { return }
                creating = false
                if original != nil && !returnFocusAfterCreation {
                    dismissRename()
                    pane.report(error)
                    return
                }
                creationError = error.localizedDescription
                if original == nil { nameFocused = true }
                else if visible && browser.activePaneRemote == remote { focusTarget = id; focusRequest = UUID() }
            }
        }
    }

    private func showProperties(_ file: BrowserFile) {
        let location = currentDirectory
        Task {
            do {
                let details = try await browser.properties(file, remote: remote)
                pane.issue = nil
                properties = FilePropertiesSnapshot(
                    directory: location, file: details.file, attributes: details.attributes,
                    target: details.target.map { BrowserFile.absoluteLinkTarget($0, link: file.path) }
                )
            } catch { pane.report(error) }
        }
    }

    private func handleTableKey(_ press: KeyPress) -> KeyPress.Result {
        guard visible, !filterFocused, creationID == nil else { return .ignored }
        let modifiers = press.modifiers.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty, browser.activePaneRemote == remote {
            if press.key == .space, !navigationUnavailable {
                let ids = selectedFiles
                guard ids.count == 1, let file = files.first(where: { ids.contains($0.id) }),
                      !file.displaysAsFolder, !file.isSymlink || file.linkTarget == .file else { return .ignored }
                preview(file)
                return .handled
            }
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
        if delete && modifiers.isEmpty { return .handled }
        let standardDelete = modifiers == .command && delete
        let permanentDelete = isLocalPane && modifiers == [.command, .shift] && delete
        if standardDelete && isSMBVolume { return .handled }
        if standardDelete || permanentDelete {
            guard !unavailable, !browser.removing, !selectedFiles.isEmpty else { return .handled }
            browser.activePaneRemote = remote
            selection.wrappedValue = selectedFiles
            browser.removeSelection(remote: remote, permanently: permanentDelete)
            return .handled
        }
        return handleTypeSearch(press)
    }

    private func performFileAction(_ action: SessionManagerCommands.FileAction) {
        browser.activePaneRemote = remote
        switch action {
        case .goToFolder:
            filterFocused = false
            browser.focusPath()
        case .parent:
            if let parentEntry { enterDirectory(parentEntry) }
        case .open:
            openSelection(selection.wrappedValue)
        case .back, .forward:
            browser.navigateHistory(remote: remote, forward: action == .forward)
        case .refresh:
            navigate(directory)
        case .newFile:
            newItem(file: true)
        case .newFolder:
            newItem(file: false)
        case .toggleHidden:
            browser.showHidden.toggle()
        case .copyPath:
            copyPaths(selectedFiles)
        }
    }

    private func copyPaths(_ ids: Set<String>) {
        BrowserClipboard.copyPaths(ids, files: files, directory: currentDirectory)
    }

    private func openSelectedProperties() {
        let ids = selectedFiles
        guard !navigationUnavailable, ids.count == 1,
              let file = files.first(where: { ids.contains($0.id) }) else { return }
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
        let model = browser, target = pane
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
                guard model?.right === target, model?.remotePath == expectedRemote, model?.localPath == expectedLocal else {
                    target.issue = BrowserIssue("Directory changed. Drop the files again.")
                    return
                }
                let value = batch.result()
                if value.failed { target.issue = BrowserIssue("Some dropped files could not be read.") }
                else { model?.upload(value.urls, dropped: true) }
            }
        } else {
            for provider in providers {
                provider.loadDataRepresentation(forTypeIdentifier: Self.dragType) { [weak model] data, _ in
                    DispatchQueue.main.async {
                        guard let data else { target.issue = BrowserIssue("Couldn’t read the dropped files."); return }
                        guard model?.left === target, model?.localPath == expectedLocal, model?.remotePath == expectedRemote else {
                            target.issue = BrowserIssue("Directory changed. Drop the files again.")
                            return
                        }
                        target.issue = nil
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
