import Observation
import Foundation
import AppKit
import Darwin

@MainActor
@Observable
final class SFTPBrowserModel {
    let id = UUID()
    let localOnly: Bool
    var leftTitle: String { localOnly ? "Left" : "Local" }
    var rightTitle: String { localOnly ? "Right" : "Remote" }
    func copyDestinationTitle(remote: Bool) -> String { remote ? rightTitle : leftTitle }
    let transferQueue: SFTPTransferQueue
    private let endpoint: String?
    private let localPathPreference: String?
    let bookmarkDestination: String?
    private(set) var left = BrowserPaneState(path: FileManager.default.homeDirectoryForCurrentUser.path)
    private(set) var right = BrowserPaneState(path: "")
    func pane(remote: Bool) -> BrowserPaneState { remote ? right : left }

    var localPath: String { left.directory.canonicalPath }
    var remotePath: String { right.directory.canonicalPath }
    private var remoteNavigationPath: String { right.directory.logicalPath }
    private(set) var skippedRemoteNames = 0
    private let hiddenFilesPreferenceKey: String?
    var showHidden = true {
        didSet {
            guard showHidden != oldValue else { return }
            if let hiddenFilesPreferenceKey {
                UserDefaults.standard.set(showHidden, forKey: hiddenFilesPreferenceKey)
            }
            left.selection = []; right.selection = []
        }
    }
    // A removal can overlap navigation. Either invalidates a pending directory refresh.
    private(set) var operationID = UUID()
    private(set) var removing = false
    private(set) var progress: SFTPProgress?
    private(set) var moveProgress: MoveProgress?
    private var foregroundID: UUID?
    private(set) var copyingFiles = false
    @ObservationIgnored private var foreground: Task<Void, Never>?
    @ObservationIgnored private var removal: Task<Void, Never>?

    var busy: Bool { foregroundID != nil }
    var canBrowse: Bool { !busy || copyingFiles }
    var transferStatusDismissed = false
    private let connection: BrowserConnectionLifecycle
    private var client: SFTPClient { connection.client }
    private var listings: BrowserListingCoordinator { connection.listings }
    private var linkLookup: RemoteLinkResolver { connection.linkLookup }
    var loadingCopyDirectory: Bool { listings.loadingCopyDirectory }
    var loadingLocal: Bool { listings.loadingLocal }
    var disconnected: Bool { connection.disconnected }
    var activePaneRemote = true
    private(set) var paneFocusRequest = UUID()
    func openLocalShell(in directory: String) {
        guard localOnly, !directory.isEmpty else { return }
        app?.openLocalShell(in: directory)
    }

    var canArrangePanes: Bool {
        localOnly && !disconnected && !busy && !removing && !loadingLocal && !loadingCopyDirectory &&
            !left.blocksPaneCommands && !right.blocksPaneCommands && !remotePath.isEmpty
    }

    func swapPanes() {
        guard canArrangePanes else { return }
        (left, right) = (right, left)
        transferQueue.localPath = localPath
        transferQueue.remotePath = remotePath
        switchActivePane()
    }

    var canEqualizePanes: Bool {
        canArrangePanes && !localPath.utf8.elementsEqual(remotePath.utf8)
    }

    func equalizePanes() {
        guard canEqualizePanes else { return }
        let source = pane(remote: activePaneRemote)
        let target = pane(remote: !activePaneRemote)
        // Reuse the current listing. The destination watcher reconciles subsequent changes.
        target.navigate(to: source.directory, historyPosition: nil)
        target.selection = []
        target.replaceFiles(source.files, available: source.availableBytes)
        transferQueue.localPath = localPath
        transferQueue.remotePath = remotePath
    }

    func switchActivePane() {
        activePaneRemote.toggle()
        focusActivePane()
    }
    func focusActivePane() {
        paneFocusRequest = UUID()
    }
    private(set) var filterFocusRequest = UUID()
    private(set) var pathFocusRequest = UUID()
    func directoryCompletions(parent: String, prefix: String, remote: Bool) async throws -> [String] {
        let source = pane(remote: remote)
        let local = !remote || localOnly
        let folder = parent == "/" ? parent : String(parent.dropLast())
        let current = folder.utf8.elementsEqual(source.directory.logicalPath.utf8)
        let cached = current ? source.files : nil
        let matches: @Sendable (String) -> Bool = { name in
            BrowserFile.validName(name) && name.utf8.starts(with: prefix.utf8)
                && (!name.hasPrefix(".") || prefix.hasPrefix("."))
        }
        if local {
            let lookup = Task.detached(priority: .userInitiated) {
                if let cached { return cached.filter { $0.displaysAsFolder && matches($0.name) }.map(\.name) }
                let base = (folder as NSString).expandingTildeInPath
                let manager = FileManager.default
                return try manager.contentsOfDirectory(atPath: base).filter { name in
                    try Task.checkCancellation()
                    guard matches(name) else { return false }
                    var directory: ObjCBool = false
                    return manager.fileExists(atPath: (base as NSString).appendingPathComponent(name),
                                              isDirectory: &directory) && directory.boolValue
                }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
            return try await withTaskCancellationHandler { try await lookup.value } onCancel: { lookup.cancel() }
        }
        guard !disconnected, canBrowse else { return [] }
        let candidates = cached?.filter { matches($0.name) }
        if let candidates, !candidates.contains(where: { $0.isSymlink && $0.linkTarget == nil }) {
            return candidates.filter(\.displaysAsFolder).map(\.name)
        }
        // Never interrupt the browser's main channel or prompt for sudo just to complete a path.
        let channel = client.linkLookupChannel(cachedPassword: connection.sudoPasswordInMemory)
        defer { channel.shutdown() }
        return try await withTaskCancellationHandler {
            try await channel.perform { client in
                let files = try candidates ?? client.listForBrowser(folder).files.filter { matches($0.name) }
                return try client.resolvingLinks(in: files).filter(\.displaysAsFolder).map(\.name)
            }
        } onCancel: { channel.shutdown() }
    }

    func focusPath() { pathFocusRequest = UUID() }
    func focusFilter() { filterFocusRequest = UUID() }
    private(set) var status = ""
    var error: String?
    private(set) var temporaryNotice: String?
    @ObservationIgnored private var temporaryNoticeTask: Task<Void, Never>?

    func showUnavailableLink(_ name: String) {
        showTemporaryNotice("The target of “" + name + "” is unavailable.")
    }

    private func showTemporaryNotice(_ message: String) {
        temporaryNoticeTask?.cancel()
        temporaryNotice = message
        temporaryNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.temporaryNotice = nil
        }
    }

    var canCancelOperation: Bool { connection.canCancelOperation }
    private let loginIsRoot: Bool
    var rootPrivileges: Bool { loginIsRoot || sudoEnabled }
    var sudoEnabled: Bool { connection.sudoEnabled }
    var canSwitchSudo: Bool { !loginIsRoot && connection.canSwitch && !busy && !removing && !transferQueue.running && !transferQueue.hasPending && editors.keys.allSatisfy({ !$0.remote }) && pendingMoveCleanup == nil }
    @ObservationIgnored private var removalNeedsRefresh = false
    @ObservationIgnored private var removalError: String?
    private(set) var removalPath = ""
    private struct EditorKey: Hashable {
        let path: String
        let readOnly: Bool
        var remote = true

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.remote == rhs.remote && lhs.readOnly == rhs.readOnly && lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }
        func hash(into hasher: inout Hasher) {
            hasher.combine(remote)
            hasher.combine(readOnly)
            hasher.combine(Data(path.utf8))
        }
    }
    private var editors: [EditorKey: RemoteTextEditor] = [:]
    var openEditorCount: Int { editors.count }

    func activateEditorIfOpen() {
        let selected = editors.values.first { editor in
            guard let window = editor.window else { return false }
            return window.isKeyWindow || window.tabGroup?.selectedWindow === window
        } ?? editors.values.first
        selected?.activate()
    }

    private weak var blockingEditor: RemoteTextEditor?
    private let jumpEndpoint: String?
    private var editorWarningKey: EditorKey?
    private var editorWarningMessage: String?
    var blockedEditorPath: String? {
        guard error == editorWarningMessage else { return nil }
        if let editor = blockingEditor, editor.isOpen { return editor.documentPath }
        guard let key = editorWarningKey, editors[key] != nil else { return nil }
        return key.path
    }
    func activateBlockedEditor() {
        guard blockedEditorPath != nil else { return }
        if let editor = blockingEditor, editor.isOpen { editor.activate(); return }
        guard let key = editorWarningKey else { return }
        editors[key]?.activate()
    }

    private func requireClosedEditors(for paths: [String], remote: Bool = true, action: String = "moving") throws {
        let isRemote = remote && !localOnly
        let editor: RemoteTextEditor?
        if isRemote {
            editor = endpoint.flatMap { RemoteTextEditor.remoteEditor(blocking: paths, endpoint: $0, jumpEndpoint: jumpEndpoint) }
        } else {
            editor = RemoteTextEditor.localEditor(blocking: paths)
        }
        if let editor {
            let name = (editor.documentPath as NSString).lastPathComponent
            let message = "Close the \(isRemote ? "remote" : "local") editor for “\(name)” before \(action) this item."
            blockingEditor = editor
            editorWarningKey = nil
            editorWarningMessage = message
            throw MutyError(message)
        }
        if let key = editors.keys.first(where: { key in
            (localOnly || key.remote == remote) && paths.contains {
                if localOnly { return SFTPTransferAdapter.localItemContains($0, key.path) }
                return key.path == $0 || key.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/")
            }
        }) {
            let name = (key.path as NSString).lastPathComponent
            let message = "Close the \(remote && !localOnly ? "remote" : "local") editor for “\(name)” before \(action) this item."
            blockingEditor = nil
            editorWarningKey = key
            editorWarningMessage = message
            throw MutyError(message)
        }
    }
    @ObservationIgnored private weak var app: AppModel?
    init(localOnly: Bool = false, sudoArguments: [String]? = nil, sudoPTYArguments: [String]? = nil, sudoReadyMarker: String = "R", loginIsRoot: Bool = false, client: SFTPClient, app: AppModel, sessionID: UUID, transferQueue: SFTPTransferQueue, endpoint: String? = nil, sftpLocalPath: String? = nil, jumpEndpoint: String? = nil, temporary: Bool = false, filesProfileID: UUID? = nil, filesShowHidden: Bool? = nil) {
        self.localOnly = localOnly
        activePaneRemote = localOnly ? false : true
        self.loginIsRoot = loginIsRoot
        self.endpoint = endpoint
        self.jumpEndpoint = jumpEndpoint
        let bookmarkScope = temporary ? "quick-connect" : (filesProfileID ?? sessionID).uuidString
        bookmarkDestination = localOnly ? SFTPBookmarks.filesDestination
            : endpoint.map { bookmarkScope + "|" + String($0.count) + ":" + $0 + (jumpEndpoint ?? "") }
        self.connection = BrowserConnectionLifecycle(client: client, localOnly: localOnly, sudoArguments: sudoArguments,
                                                     sudoPTYArguments: sudoPTYArguments, sudoReadyMarker: sudoReadyMarker)
        self.app = app
        localPathPreference = localOnly || temporary ? nil : "sftp-local-" + sessionID.uuidString
        self.transferQueue = transferQueue
        let preferenceKey = localOnly ? "files-show-hidden-" + (filesProfileID?.uuidString ?? "temporary") : nil
        hiddenFilesPreferenceKey = preferenceKey
        if let preferenceKey, filesProfileID != nil {
            let baselineKey = preferenceKey + "-profile-default"
            let previous = UserDefaults.standard.object(forKey: baselineKey) as? Bool
            let current = filesShowHidden ?? true
            if previous != nil && previous != current {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
            UserDefaults.standard.set(current, forKey: baselineKey)
            showHidden = current
        }
        if let preferenceKey, let saved = UserDefaults.standard.object(forKey: preferenceKey) as? Bool {
            showHidden = saved
        }
        transferQueue.attach(owner: id, executor: transferAdapter(for: client), privilege: loginIsRoot ? .root : .user)
        if localOnly {
            navigateLocal(transferQueue.localPath ?? localPath)
        } else {
            let saved = localPathPreference.flatMap { UserDefaults.standard.string(forKey: $0) }
            let paths = [transferQueue.localPath, saved, sftpLocalPath].compactMap { path -> String? in
                guard let path, !path.contains("\0") else { return nil }
                let expanded = (path as NSString).expandingTildeInPath
                return expanded.hasPrefix("/") ? expanded : nil
            }
            navigateLocal(localPath, preferredPaths: paths)
        }
    }

    private func transferAdapter(for client: SFTPClient) -> SFTPTransferAdapter {
        SFTPTransferAdapter(client: client, localOnly: localOnly, validateDestination: { [weak self] target, remote in
            guard let self else { throw CancellationError() }
            do { try self.requireClosedEditors(for: [target], remote: remote, action: "replacing") }
            catch { self.error = error.localizedDescription; throw error }
        })
    }

    func toggleSudo() {
        let enabling = !sudoEnabled
        guard canSwitchSudo, let candidate = connection.beginSwitch(enabling: enabling) else { return }
        error = nil; status = enabling ? "Starting SFTP as root…" : "Starting regular SFTP…"
        let directory = remotePath
        beginOperation()
        foreground = Task { [weak self] in
            guard let self else { candidate.shutdown(); return }
            do {
                let result = try await candidate.perform { channel in
                    let path: String
                    do { path = try channel.canonical(directory.isEmpty ? "." : directory); return (path, try channel.directoryListing(path)) }
                    catch { let home = try channel.canonical("."); return (home, try channel.directoryListing(home)) }
                }
                try Task.checkCancellation()
                guard !disconnected else { throw CancellationError() }
                transferQueue.attach(owner: id, executor: transferAdapter(for: candidate), privilege: enabling ? .root : .user)
                connection.activate(candidate, enabling: enabling)
                applyRemoteDirectory(result, requested: result.0 == directory ? remoteNavigationPath : result.0)
                status = "Finishing previous SFTP channel…"
                if let warning = await connection.finishSwitch() { self.error = warning }
                if !disconnected { status = enabling ? "SFTP · root" : "SFTP connected" }
            } catch {
                connection.abortSwitch(candidate, enabling: enabling)
                if error is CancellationError { status = "Cancelled" }
                else { self.error = error.localizedDescription; status = "Failed" }
            }
            finishOperation()
        }
    }

    func bookmarkDestination(remote: Bool) -> String? {
        localOnly || !remote ? SFTPBookmarks.filesDestination : bookmarkDestination
    }

    func promptForBookmark(remote: Bool = false) {
        let alert = NSAlert()
        alert.messageText = localOnly || !remote ? "Add Folder Bookmark" : "Add SFTP Bookmark"
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Name"
        let directory = remote ? remoteNavigationPath : localPath
        field.stringValue = (directory as NSString).lastPathComponent
        field.setAccessibilityLabel("Bookmark name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runWithoutAnimation() == .alertFirstButtonReturn { saveBookmark(named: field.stringValue, remote: remote) }
    }

    private func saveBookmark(named input: String, remote: Bool) {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let localBookmark = localOnly || !remote
        let directory = remote ? remoteNavigationPath : localPath
        guard !busy, !disconnected, !name.isEmpty,
              let bookmarkDestination = bookmarkDestination(remote: remote),
              !(localBookmark ? directory : remotePath).isEmpty else { return }
        let store = SFTPBookmarks.shared
        let bookmarks = store.byDestination[bookmarkDestination] ?? []
        guard !bookmarks.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            error = "A bookmark with that name already exists."
            return
        }
        do {
            try store.save(bookmarks + [SFTPBookmark(name: name, localPath: localPath, remotePath: remoteNavigationPath,
                                                   directoryPath: localBookmark ? directory : nil)],
                           for: bookmarkDestination)
        } catch { self.error = error.localizedDescription }
    }

    func removeBookmark(_ bookmark: SFTPBookmark, remote: Bool) {
        guard let bookmarkDestination = bookmarkDestination(remote: remote) else { return }
        let store = SFTPBookmarks.shared
        do {
            try store.save((store.byDestination[bookmarkDestination] ?? []).filter { $0.id != bookmark.id },
                           for: bookmarkDestination)
        } catch { self.error = error.localizedDescription }
    }

    func openBookmark(_ bookmark: SFTPBookmark, remote: Bool = false, directoryPath: String? = nil) {
        guard !busy, !disconnected else { return }
        if localOnly || !remote {
            let path = directoryPath ?? bookmark.directoryPath ?? bookmark.localPath
            if remote { navigateRemote(path) }
            else { navigateLocal(path) }
            return
        }
        listings.cancelLocal()
        linkLookup.cancel()
        run("Opening bookmark…", work: { client in
            let local = try BrowserListingCoordinator.readLocalDirectory(bookmark.localPath)
            let path = try client.canonical(bookmark.remotePath)
            return (local, (path, try client.directoryListing(path)))
        }) { [weak self] value in
            self?.applyLocalDirectory(value.0)
            self?.applyRemoteDirectory(value.1, requested: bookmark.remotePath)
        }
    }

    func start() {
        if remotePath.isEmpty && !busy && !disconnected {
            let initialPath = localOnly
                ? transferQueue.remotePath ?? FileManager.default.homeDirectoryForCurrentUser.path
                : "."
            navigateRemote(initialPath, restoring: true)
        }
    }

    // Reads and editor saves run inside an existing caller task.
    private func beginOperation(id: UUID = UUID(), copying: Bool = false) {
        operationID = id
        foregroundID = id
        copyingFiles = copying
        progress = nil
    }

    // Release the slot before a completion handler schedules the next listing.
    private func finishOperation() {
        foreground = nil
        foregroundID = nil
        moveProgress = nil
        copyingFiles = false
        progress = nil
    }

    private func cancelJobs() {
        foreground?.cancel()
        removal?.cancel()
    }

    private func progressSink(for id: UUID) -> SFTPProgressSink {
        SFTPProgressSink { [weak self] in self?.publishProgress($0, for: id) }
    }

    private func publishProgress(_ value: SFTPProgress, for id: UUID) {
        guard foregroundID == id, foreground?.isCancelled != true else { return }
        progress = value
    }

    private func stopOperations() {
        copyingFiles = false
        transferQueue.detach(owner: id)
        cancelJobs()
    }

    func disconnect(preserveCleanupPassword: Bool = false) {
        connection.disconnect(preserveCleanupPassword: preserveCleanupPassword, stopOperations: stopOperations)
        editors.filter { $0.key.remote && !localOnly }.values.forEach { $0.connectionEnded() }
    }
    func finishForQuit() async {
        if let warning = await connection.finishForQuit(stopOperations: stopOperations) {
            app?.reportCleanupError(warning)
        }
    }

    @discardableResult
    private func cleanStagedFilesAfterTransfer() async -> Bool {
        guard let warning = await connection.cleanStagedFilesAfterTransfer() else { return true }
        if !disconnected { error = error.map { $0 + "\n\n" + warning } ?? warning }
        return false
    }

    func cancel() {
        guard canCancelOperation else { return }
        if connection.isSwitching {
            foreground?.cancel()
        } else {
            transferQueue.cancel(owner: id)
            cancelJobs()
        }
        connection.cancelChannels()
    }

    func directoryHistory(remote: Bool) -> [(position: Int, path: String)] {
        let history = pane(remote: remote).history
        return history.paths.enumerated().reversed().map { (position: $0.offset, path: $0.element) }
    }

    func navigateHistory(remote: Bool, position: Int) {
        let history = pane(remote: remote).history
        guard canBrowse, !remote || !disconnected, history.paths.indices.contains(position) else { return }
        if remote {
            navigateRemote(history.paths[position], historyPosition: position)
        } else {
            navigateLocal(history.paths[position], historyPosition: position)
        }
    }

    func canNavigateHistory(remote: Bool, forward: Bool) -> Bool {
        let history = pane(remote: remote).history
        let target = history.index + (forward ? 1 : -1)
        return canBrowse && (!remote || !disconnected) && history.paths.indices.contains(target)
    }

    func navigateHistory(remote: Bool, forward: Bool) {
        guard canNavigateHistory(remote: remote, forward: forward) else { return }
        let history = pane(remote: remote).history
        let target = history.index + (forward ? 1 : -1)
        if remote {
            navigateRemote(history.paths[target], historyPosition: target)
        } else {
            navigateLocal(history.paths[target], historyPosition: target)
        }
    }

    @discardableResult
    func navigateLocal(_ path: String, preferredPaths: [String] = [], historyPosition: Int? = nil, preservingError: Bool = false, preservingSelection: Bool = false, recoveringMissingDirectory: Bool = false) -> Task<Void, Never>? {
        guard canBrowse else { return nil }
        if !preservingError { error = nil }
        let startedDuringCopy = copyingFiles
        return listings.navigateLocal(path, preferredPaths: preferredPaths, recoveringMissingDirectory: recoveringMissingDirectory) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let directory):
                let previousError = self.error
                let selection = self.left.selection
                self.applyLocalDirectory(directory, historyPosition: historyPosition)
                if preservingSelection { self.left.selection = selection.intersection(Set(directory.files.map(\.id))) }
                self.error = previousError
                if startedDuringCopy, !self.copyingFiles, !self.busy, !self.disconnected {
                    self.navigateLocal(directory.path, preservingError: true, preservingSelection: true)
                }
            case .failure(let error):
                if !preservingError && self.error == nil { self.error = error.localizedDescription }
            }
        }
    }

    private func applyLocalDirectory(_ directory: (path: String, files: [BrowserFile], available: UInt64?), historyPosition: Int? = nil) {
        let selection = selectionAfterAscending(from: localPath, to: directory.path, files: directory.files, remote: false)
        left.navigate(to: BrowserDirectory(canonicalPath: directory.path), historyPosition: historyPosition)
        transferQueue.localPath = left.directory.canonicalPath
        if let localPathPreference { UserDefaults.standard.set(directory.path, forKey: localPathPreference) }
        left.replaceFiles(directory.files, available: directory.available)
        left.selection = selection
        error = nil
    }
    func localHome() { navigateLocal(FileManager.default.homeDirectoryForCurrentUser.path) }
    func remoteUp() { navigateRemote(right.directory.parentPath) }
    func goRemoteHome() { navigateRemote(localOnly ? FileManager.default.homeDirectoryForCurrentUser.path : ".") }
    func enterRemoteDirectory(_ file: BrowserFile) {
        guard !localOnly, let route = try? right.directory.childPath(file.name) else { return }
        navigateRemote(file.path, logicalPath: route)
    }


    func navigateRemote(_ path: String, logicalPath: String? = nil, restoring: Bool = false, historyPosition: Int? = nil, recoveringMissingDirectory: Bool = false) {
        if copyingFiles {
            guard !disconnected else { return }
            linkLookup.cancel()
            listings.navigateDuringCopy(path, logicalPath: logicalPath, client: client, pane: right,
                apply: { [weak self] directory in
                    guard let self else { return }
                    let status = self.status, error = self.error
                    self.applyRemoteDirectory(directory, requested: logicalPath ?? path, historyPosition: historyPosition)
                    self.status = status; self.error = error
                },
                refresh: { [weak self] in self?.refreshRemoteFiles($0) },
                failure: { [weak self] in self?.error = $0.localizedDescription })
            return
        }
        guard !busy, !disconnected else { return }
        linkLookup.cancel()
        listings.closeCopyListing()
        run("Loading directory…", work: { client in
            try BrowserListingCoordinator.readRemoteDirectory(path, logicalPath: logicalPath, client: client,
                restoring: restoring, recoveringMissingDirectory: recoveringMissingDirectory)
        }) { [weak self] value in self?.applyRemoteDirectory((value.0, value.1), requested: value.2, historyPosition: historyPosition) }
    }

    private func applyRemoteDirectory(_ directory: (path: String, listing: SFTPClient.BrowserListing),
                                      requested: String, historyPosition: Int? = nil) {
        let next = BrowserDirectory(canonicalPath: directory.path, requested: localOnly ? nil : requested)
        let route = next.logicalPath
        let previous = remoteNavigationPath
        var selection = Set<String>()
        if activePaneRemote, !previous.isEmpty, previous != "/",
           (previous as NSString).deletingLastPathComponent == route {
            // Rows use canonical paths even when the parent is itself a symlink.
            let name = (previous as NSString).lastPathComponent
            if let child = directory.listing.files.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
                selection.insert(child.id)
            }
        }
        right.navigate(to: next, historyPosition: historyPosition)
        transferQueue.remotePath = next.canonicalPath
        applyRemoteListing(directory.listing); right.selection = selection
        status = ""
    }

    private func selectionAfterAscending(from previousPath: String, to path: String, files: [BrowserFile], remote: Bool) -> Set<String> {
        guard activePaneRemote == remote, previousPath != path, !previousPath.isEmpty,
              (previousPath as NSString).deletingLastPathComponent == path,
              files.contains(where: { $0.id == BrowserFile.selectionID(previousPath) }) else { return [] }
        return [BrowserFile.selectionID(previousPath)]
    }

    private func applyRemoteListing(_ listing: SFTPClient.BrowserListing) {
        right.replaceFiles(listing.files, available: listing.available)
        skippedRemoteNames = listing.skipped
        guard !localOnly, !disconnected else { linkLookup.cancel(); return }
        let revision = right.filesRevision
        linkLookup.resolve(listing.files, client: client, cachedPassword: connection.sudoPasswordInMemory) { [weak self] resolved in
            guard let self, !self.disconnected else { return }
            self.right.applyResolvedLinks(resolved, forRevision: revision)
        }
    }

    func refreshWatchedDirectory(_ path: String, remote: Bool, canApply: () -> Bool) async -> Bool {
        guard canApply() else { return false }
        let requestOperation = operationID
        return await listings.refreshWatchedDirectory(path, rightPane: remote, canApply: {
            canApply() && self.operationID == requestOperation
        }) { directory in
            var ids = Set(directory.files.map(\.id))
            // The table adds this row itself, so it is absent from the filesystem listing.
            if path != "/" { ids.insert(BrowserFile.selectionID((path as NSString).deletingLastPathComponent)) }
            let state = pane(remote: remote)
            state.availableBytes = directory.available
            guard state.files != directory.files else { return }
            state.selection.formIntersection(ids)
            if remote {
                applyRemoteListing((directory.files, 0, directory.available))
            } else {
                state.replaceFiles(directory.files, available: directory.available)
            }
        }
    }

    func refreshAvailableBytes(for pane: BrowserPaneState) async {
        let path = pane.directory.canonicalPath
        let revision = pane.filesRevision
        guard !path.isEmpty, !Task.isCancelled else { return }
        let bytes: UInt64?
        if localOnly || pane === left {
            bytes = await Task.detached(priority: .utility) { SFTPClient.localAvailableBytes(path) }.value
        } else {
            guard !disconnected, !busy, !removing, !loadingCopyDirectory else { return }
            bytes = try? await client.perform(existingChannelOnly: true) { try $0.remoteAvailableBytes(path) }
        }
        guard let bytes, !Task.isCancelled, pane.directory.canonicalPath == path,
              pane.filesRevision == revision else { return }
        pane.availableBytes = bytes
    }

    func refresh(preservingError: Bool = false) {
        guard !busy else { return }
        let message = preservingError ? error : nil
        if !loadingLocal { navigateLocal(localPath, preservingError: preservingError) }
        if !disconnected, !loadingCopyDirectory { navigateRemote(remoteNavigationPath.isEmpty ? "." : remoteNavigationPath) }
        if preservingError { error = message }
    }

    private func startCopyBrowsing() {
        listings.startCopyBrowsing(client: client, left: left, right: right, queue: transferQueue,
            updateRemote: { [weak self] listing in
                guard let self else { return }
                right.availableBytes = listing.available
                // STAT enrichment is not part of the server's directory snapshot.
                let unchanged = right.files.elementsEqual(listing.files) { displayed, fresh in
                    var entry = displayed
                    if !self.localOnly { entry.linkTarget = nil }
                    return entry == fresh
                }
                if !unchanged || skippedRemoteNames != listing.skipped {
                    self.refreshRemoteFiles(listing)
                }
            },
            updateLocal: { [weak self] path in
                guard let self else { return false }
                return await self.refreshWatchedDirectory(path, remote: false) {
                    self.copyingFiles && !self.loadingLocal && !self.disconnected && self.localPath == path
                }
            })
    }

    private func refreshRemoteFiles(_ listing: SFTPClient.BrowserListing) {
        applyRemoteListing(listing)
        right.selection.formIntersection(Set(listing.files.map(\.id)))
    }

    private func run<T>(_ title: String, localExecution: Bool = false, refreshAfter: Bool = false, copying: Bool = false,
                        operation: UUID = UUID(), interruptedMoveCount: (() -> Int)? = nil,
                        work: @escaping (SFTPClient) throws -> T, success: @escaping (T) -> Void = { _ in }) {
        guard !busy, !disconnected else { return }
        error = nil; status = title
        if copying { startCopyBrowsing() } else { listings.stopCopyBrowsing() }
        beginOperation(id: operation, copying: copying)
        foreground = Task { [weak self] in
            guard let self else { return }
            do {
                let executor = localExecution ? SFTPClient(localFilesystem: true, arguments: []) : client
                let value = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await executor.perform(work)
                } onCancel: {
                    if localExecution { executor.cancel() }
                }
                try Task.checkCancellation()
                status = "Completed"; success(value)
            } catch TextDocumentReadError.nonRegularFile {
                status = "Failed"
                showTemporaryNotice(TextDocumentReadError.nonRegularFile.localizedDescription)
            } catch {
                let cancelled = error is CancellationError
                status = cancelled ? "Cancelled" : "Failed"
                if !cancelled { self.error = error.localizedDescription }
                if let moved = interruptedMoveCount?(), moved > 0 {
                    let result = cancelled ? "Move cancelled." : "Move stopped."
                    let count = moved == 1 ? "1 item was already moved." : "\(moved) items were already moved."
                    let notice = result + " " + count
                    self.error = self.error.map { notice + "\n" + $0 } ?? notice
                }
            }
            if copying { await cleanStagedFilesAfterTransfer() }
            finishOperation()
            listings.stopCopyBrowsing()
            if !refreshAfter {
                refreshAfterRemovalIfNeeded()
                processTransfers()
            }
            if refreshAfter && !disconnected {
                let message = error
                if !loadingLocal { navigateLocal(localPath, preservingError: true) }
                error = message
                guard !loadingCopyDirectory else { return }
                // Refresh after cancelled/failed transfers too; staged files are
                // cleaned through the next SFTP channel before listing.
                let lastStatus = status
                let directory = remotePath
                run("Refreshing…", work: { client in try client.directoryListing(directory) }) { entries in
                    self.applyRemoteListing(entries); self.right.selection = []; self.status = lastStatus
                    self.error = message
                }
            }
        }
    }

    private var pendingMoveCleanup: PendingMoveCleanup?
    private let fileClipboard = BrowserClipboard()
    var canPasteFiles: Bool { !loadingLocal && pendingMoveCleanup == nil && fileClipboard.hasFiles && !busy && !disconnected && !removing }
    var moveCleanupNotice: String? { pendingMoveCleanup?.notice }
    var canRetryMoveCleanup: Bool { pendingMoveCleanup?.targetSnapshot != nil && !busy && !disconnected && !removing }

    func keepMoveCopy() {
        guard !busy, let move = pendingMoveCleanup else { return }
        fileClipboard.completeMove(move.source, clipboardID: move.clipboardID)
        pendingMoveCleanup = nil
        error = nil
    }

    func retryMoveCleanup() {
        guard canRetryMoveCleanup, let move = pendingMoveCleanup else { return }
        do { try requireClosedEditors(for: [move.source], remote: move.sourceRemote) }
        catch { self.error = error.localizedDescription; return }
        let operation = UUID()
        let sink = progressSink(for: operation)
        let files = move.sourceSnapshot.values.filter { !$0.isDirectory }.sorted { $0.path < $1.path }
        let details = MoveProgress(files: files, sourceRemote: move.sourceRemote)
        details.register(files.map(\.path), source: move.source, target: move.target, directory: false)
        moveProgress = details
        run("Checking saved copy…", refreshAfter: true, operation: operation, work: { client in
            try move.retry(using: client, sink: sink, details: details)
            DispatchQueue.main.sync { [weak self] in
                self?.fileClipboard.completeMove(move.source, clipboardID: move.clipboardID)
                self?.pendingMoveCleanup = nil
            }
        })
    }

    @discardableResult
    func copyFiles(_ ids: Set<String>, remote: Bool, cut: Bool) -> Bool {
        guard remote || !loadingLocal else { return false }
        do {
            return try fileClipboard.copy(ids, from: pane(remote: remote), remote: remote, cut: cut,
                                          validateMove: { try self.requireClosedEditors(for: $0, remote: $1) })
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func pasteFiles(remote: Bool) {
        guard canPasteFiles else { return }
        let clipboard: BrowserClipboard.Snapshot
        do {
            guard let snapshot = try fileClipboard.snapshotForPaste(validateMove: { try self.requireClosedEditors(for: $0, remote: $1) }) else { return }
            clipboard = snapshot
        } catch {
            self.error = error.localizedDescription
            return
        }
        let destination = remote ? remotePath : localPath
        guard !destination.isEmpty else { return }
        if localOnly && !clipboard.cut {
            let request: SFTPTransferRequest = remote
                ? .upload(clipboard.files.map { URL(fileURLWithPath: $0.path) }, to: destination)
                : .download(clipboard.files, to: destination)
            processTransfers(request: request)
            return
        }
        if clipboard.cut && !localOnly && clipboard.remote != remote {
            moveProgress = MoveProgress(files: clipboard.files, sourceRemote: clipboard.remote)
        }
        let pasteID = UUID()
        var movedCount = 0
        let operation = BrowserPasteOperation(
            clipboard: clipboard, directory: pane(remote: remote).directory, remote: remote,
            localOnly: localOnly,
            sink: progressSink(for: pasteID), move: moveProgress,
            validateEditors: { paths, action in
                try self.requireClosedEditors(for: paths, remote: false, action: action)
            },
            recordMove: { movedCount += 1 },
            completeMove: { [weak self] file in
                self?.fileClipboard.completeMove(file.path, clipboardID: clipboard.id)
            },
            reportFailure: { [weak self] move, message in
                if let move { self?.pendingMoveCleanup = move }
                self?.error = message
            })
        run(operation.action + "…", refreshAfter: true, copying: true, operation: pasteID,
            interruptedMoveCount: clipboard.cut ? { movedCount } : nil,
            work: operation.perform, success: { moved in
            if operation.crossPaneMove {
                let message = moved == 1 ? "Moved 1 file" : "Moved \(moved) files"
                self.transferQueue.showCompletion(owner: self.id, message: message, kind: .success)
            }
        })
    }

    func moveSelection(remote: Bool) {
        guard pendingMoveCleanup == nil, !busy, !removing, !loadingLocal, !disconnected, !remotePath.isEmpty else { return }
        let files = pane(remote: remote).files
        let selection = pane(remote: remote).selection
        let selected = files.filter { selection.contains($0.id) }
        guard !selected.isEmpty else { return }
        let destination = pane(remote: !remote).directory
        let destinationTitle = copyDestinationTitle(remote: !remote)
        let names = selected.map(\.name).joined(separator: "\n")
        guard confirm("Move to " + destinationTitle + "?", names + "\n\nDestination: " + destination.displayPath, action: "Move"),
              destination.canonicalPath.utf8.elementsEqual(pane(remote: !remote).directory.canonicalPath.utf8),
              destination.logicalPath.utf8.elementsEqual(pane(remote: !remote).directory.logicalPath.utf8) else { return }
        error = nil
        guard copyFiles(selection, remote: remote, cut: true) else { return }
        pasteFiles(remote: !remote)
    }

    func uploadSelection() {
        guard !loadingLocal else { return }
        upload(left.selectedFiles.map { URL(fileURLWithPath: $0.path) })
    }
    func upload(_ files: [URL]) {
        guard !files.isEmpty, !busy, !removing, !disconnected, !remotePath.isEmpty else { return }
        let destination = right.directory
        guard confirm(localOnly ? "Copy to Right?" : "Copy to Remote?", files.map(\.lastPathComponent).joined(separator: "\n") + "\n\nDestination: " + destination.displayPath, action: "Copy"),
              destination.logicalPath.utf8.elementsEqual(remoteNavigationPath.utf8),
              destination.canonicalPath.utf8.elementsEqual(remotePath.utf8) else { return }
        processTransfers(request: .upload(files, to: destination.canonicalPath))
    }
    func downloadSelection() { download(right.selectedFiles) }

    func download(_ files: [BrowserFile]) {
        guard !loadingLocal else { return }
        guard !files.isEmpty, !busy, !removing, !disconnected else { return }
        let source = right.directory
        let destination = localPath
        guard confirm(localOnly ? "Copy to Left?" : "Copy to Local?", files.map(\.name).joined(separator: "\n") + "\n\nDestination: " + destination, action: "Copy"),
              source.logicalPath.utf8.elementsEqual(remoteNavigationPath.utf8),
              source.canonicalPath.utf8.elementsEqual(remotePath.utf8),
              destination.utf8.elementsEqual(localPath.utf8) else { return }
        processTransfers(request: .download(files, to: destination))
    }
    func pauseTransfers() { transferQueue.pause(owner: id) }
    func resumeTransfers() {
        guard !removing, !disconnected else { return }
        transferQueue.resume(owner: id)
        processTransfers()
    }
    func startTransfers() {
        guard !busy, !removing, !disconnected, !remotePath.isEmpty else { return }
        transferQueue.start(owner: id)
        processTransfers()
    }
    func retryTransfers(id: UUID? = nil) {
        guard !busy, !removing, !disconnected, !remotePath.isEmpty else { return }
        let isolated = id.flatMap { id in
            transferQueue.items.first { $0.id == id && ($0.state == .interrupted || transferQueue.awaitingStart) }?.id
        }
        let mode: SFTPTransfer.Privilege = rootPrivileges ? .root : .user
        let changed = transferQueue.retries(id: id).filter { $0.privilege != mode }
        let details = changed.map { transfer in
            (transfer.source as NSString).lastPathComponent + " (" + (transfer.privilege?.rawValue ?? "unknown") + ")"
        }
        guard changed.isEmpty || confirm(
            "Retry as " + mode.rawValue + "?",
            "These transfers were queued with different or unknown privileges:\n\n" + details.joined(separator: "\n"),
            action: "Retry as " + mode.rawValue
        ) else { return }
        guard !busy, !removing, !disconnected, rootPrivileges == (mode == .root) else { return }
        transferQueue.retry(owner: self.id, id: id, approved: Set(changed.map(\.id)))
        processTransfers(only: isolated)
    }
    private func processTransfers(request: SFTPTransferRequest? = nil, only transferID: UUID? = nil) {
        guard !busy, !removing, !disconnected, !remotePath.isEmpty,
              request != nil || (transferQueue.hasPending && !transferQueue.paused &&
                                  (!transferQueue.awaitingStart || transferID != nil)) else { return }
        transferStatusDismissed = false
        let transferIDForProgress = UUID()
        startCopyBrowsing()
        if let request {
            error = nil
            switch request {
            case .upload: status = localOnly ? "Preparing copy to Right…" : "Preparing uploads…"
            case .download: status = localOnly ? "Preparing copy to Left…" : "Preparing downloads…"
            }
        }
        let directory = right.directory
        beginOperation(id: transferIDForProgress, copying: true)
        foreground = Task { [self] in
            var skippedOnCompletion: Int?
            do {
                if request != nil, !localOnly, directory.hasAlias {
                    try await client.perform { try directory.checkRoute(using: $0) }
                    try Task.checkCancellation()
                }
                try await transferQueue.run(owner: id, request: request, only: transferID,
                    resolveConflict: { BrowserTransferConflicts.resolveConflict($0, localOnly: self.localOnly) },
                    progress: { [weak self] value in
                        if self?.localOnly == true { self?.publishProgress(value, for: transferIDForProgress) }
                    }, status: { message in
                        if self.localOnly { self.status = message }
                    })
                skippedOnCompletion = transferQueue.clearSuccessful()
            } catch is CancellationError { status = "Cancelled" }
            catch { self.error = error.localizedDescription; status = "Failed" }
            let cleanupSucceeded = await cleanStagedFilesAfterTransfer()
            if let skippedOnCompletion, !disconnected, !Task.isCancelled {
                transferQueue.showCompletion(owner: id, skipped: skippedOnCompletion, cleanupSucceeded: cleanupSucceeded)
            }
            finishOperation()
            listings.stopCopyBrowsing()
            if removalNeedsRefresh { refreshAfterRemovalIfNeeded() }
            else if !disconnected { refresh(preservingError: true) }
        }
    }
    private func performBrowserRead<T>(_ work: @escaping (SFTPClient) throws -> T) async throws -> T {
        guard canBrowse, !disconnected else { throw MutyError("Wait for the current SFTP operation to finish.") }
        if copyingFiles {
            let result = try await listings.readDuringCopy(client: client, work: work)
            guard !disconnected else { throw MutyError("SSH connection ended.") }
            return result
        }
        beginOperation(); defer { finishOperation(); refreshAfterRemovalIfNeeded() }
        return try await client.perform(work)
    }

    func properties(_ file: BrowserFile, remote: Bool = true) async throws -> (file: BrowserFile, attributes: SFTPAttributes, target: String?) {
        if !remote || localOnly {
            return try await Task.detached {
                guard let attrs = try SFTPClient.localAttributes(file.path),
                      attrs.localIdentity == file.localIdentity, attrs.isSymlink == file.isSymlink else {
                    throw MutyError("The item changed. Refresh the directory.")
                }
                let target = attrs.isSymlink ? try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) : nil
                var item = file
                if let metadata = try? FileManager.default.attributesOfItem(atPath: file.path) {
                    item.ownerName = metadata[.ownerAccountName] as? String
                    item.groupName = metadata[.groupOwnerAccountName] as? String
                }
                return (item, attrs, target)
            }.value
        }
        let directory = right.directory
        return try await performBrowserRead { client in
            try directory.checkRoute(using: client)
            try client.validateDirectoryAncestors(file.path)
            guard let attributes = try client.attributes(file.path), attributes.isSymlink == file.isSymlink else {
                throw MutyError("Properties are unavailable for this file.")
            }
            var target: String?
            if attributes.isSymlink {
                do { target = try client.linkDestination(file.path) }
                catch is SFTPStatus { target = nil }
            }
            return (file, attributes, target)
        }
    }
    func changePermissions(_ file: BrowserFile, mode: String, remote: Bool, directory: BrowserDirectory) {
        guard !file.isSymlink else { return }
        guard let permissions = UInt32(mode, radix: 8), permissions <= 0o7777 else { error = "Enter Unix permissions in octal, for example 0644."; return }
        if !remote || localOnly {
            guard !busy, !disconnected else { return }
            beginOperation()
            error = nil
            status = "Changing permissions…"
            foreground = Task { [weak self] in
                guard let self else { return }
                do {
                    try await BrowserFileOperations.changeLocalPermissions(file, permissions: permissions)
                    status = "Completed"
                } catch is CancellationError {
                    status = "Cancelled"
                } catch {
                    self.error = error.localizedDescription
                    status = "Failed"
                }
                finishOperation()
                if !disconnected {
                    if !loadingLocal { navigateLocal(localPath, preservingError: true, preservingSelection: true) }
                    if localOnly { refreshOtherLocalPane(actingRemote: false) }
                }
                refreshAfterRemovalIfNeeded()
                processTransfers()
            }
            return
        }
        run("Changing permissions…", refreshAfter: true, work: { client in
            try directory.checkRoute(using: client)
            try client.setPermissions(file.path, permissions)
        })
    }
    func openLocalEditor(_ file: BrowserFile, readOnly: Bool) {
        guard !file.isDirectory, !loadingLocal else { return }
        let path: String
        if file.isSymlink {
            guard file.linkTarget == .file else { showUnavailableLink(file.name); return }
            guard let resolved = realpath(file.path, nil) else {
                showUnavailableLink(file.name)
                return
            }
            defer { free(resolved) }
            path = String(cString: resolved)
        } else {
            path = file.path
        }
        let key = EditorKey(path: path, readOnly: readOnly, remote: false)
        func existingEditor() -> RemoteTextEditor? {
            if let exact = editors[key] { return exact }
            guard localOnly else { return nil }
            return editors.first { !$0.key.remote && $0.key.readOnly == readOnly && SFTPTransferAdapter.sameLocalItem($0.key.path, path) }?.value
        }
        if let existing = existingEditor() { existing.activate(); return }
        Task { [self] in
            do {
                let snapshot = try await Task.detached { try LocalTextDocument.read(path) }.value
                if let existing = existingEditor() { existing.activate(); return }
                let controller = RemoteTextEditor(path: path, endpoint: "Local", snapshot: snapshot, readOnly: readOnly, tabGroupID: id, local: true, reload: {
                    try await Task.detached { try LocalTextDocument.read(path) }.value
                }) { [weak self] bytes, expected in
                    let result: RemoteTextSnapshot
                    do {
                        let saved = try await Task.detached {
                            var warning = false
                            let document = try LocalTextDocument.save(path, bytes: bytes, expected: expected) { warning = true }
                            return (document, warning)
                        }.value
                        result = saved.0
                        if saved.1 { self?.showTemporaryNotice("Saved. The SMB share could not preserve all optional metadata.") }
                    } catch {
                        let cause = (error as? LocalTextDocument.CreationDateError)?.cause ?? error
                        guard let self, self.localOnly, AdministratorSave.canRetry(cause, expected: expected) else { throw error }
                        let target = try AdministratorSave.destination(path)
                        guard self.confirm("Save as Administrator?", target, action: "Save as Administrator") else {
                            throw MutyError("Save cancelled.")
                        }
                        result = try await Task.detached { try AdministratorSave.save(target, bytes: bytes, expected: expected) }.value
                    }
                    self?.navigateLocal(self?.localPath ?? "", preservingError: true, preservingSelection: true)
                    if let self, self.localOnly { self.navigateRemote(self.remotePath) }
                    return result
                }
                if let anchor = editors.values.compactMap(\.window).first, let window = controller.window {
                    (anchor.tabGroup?.selectedWindow ?? anchor).addTabbedWindow(window, ordered: .above)
                }
                controller.onClose = { [weak self] in self?.editors[key] = nil }
                editors[key] = controller
                controller.showWindow(nil); controller.activate()
            } catch TextDocumentReadError.nonRegularFile {
                showTemporaryNotice(TextDocumentReadError.nonRegularFile.localizedDescription)
            } catch { self.error = error.localizedDescription }
        }
    }

    func previewRemoteText(_ file: BrowserFile) async throws -> TextPreviewContent {
        guard canBrowse, !disconnected else { throw MutyError("Wait for the current SFTP operation to finish.") }
        let directory = right.directory
        // Cancelling a preview must never interrupt a transfer on the main channel.
        let channel = client.independentChannel()
        defer { channel.shutdown() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await channel.perform { client in
                try directory.checkRoute(using: client)
                let path = file.isSymlink ? try client.canonical(file.path) : file.path
                return try client.readTextPreview(path)
            }
        } onCancel: {
            channel.shutdown()
        }
    }

    func previewRemoteLink(_ file: BrowserFile) {
        guard !localOnly, file.isSymlink, file.linkTarget == .file else { return }
        let directory = right.directory
        Task {
            do {
                let target = try await performBrowserRead { client in
                    try directory.checkRoute(using: client)
                    let path = try client.canonical(file.path)
                    guard let attrs = try client.attributes(path), attrs.isRegular else {
                        throw TextDocumentReadError.nonRegularFile
                    }
                    return BrowserFile(name: (path as NSString).lastPathComponent, path: path,
                                       isDirectory: false, isSymlink: false, size: attrs.size, modified: attrs.modified)
                }
                guard !disconnected else { return }
                openEditor(target, readOnly: true, source: directory)
            } catch { if !disconnected { showTemporaryNotice(error.localizedDescription) } }
        }
    }

    func openEditor(_ file: BrowserFile, readOnly: Bool, source: BrowserDirectory? = nil) {
        if localOnly { openLocalEditor(file, readOnly: readOnly); return }
        guard !file.isDirectory, !file.isSymlink, !removing else { return }
        let key = EditorKey(path: file.path, readOnly: readOnly)
        if let existing = editors[key] { existing.activate(); return }
        let origin = source ?? right.directory
        let read: (SFTPClient) throws -> RemoteTextSnapshot = { client in
            try origin.checkRoute(using: client)
            return try client.readDocument(file.path)
        }
        let present: (RemoteTextSnapshot) -> Void = { [weak self] snapshot in
            guard let self, !self.disconnected else { return }
            if let existing = self.editors[key] { existing.activate(); return }
            let controller = RemoteTextEditor(path: file.path, endpoint: self.endpoint, snapshot: snapshot, readOnly: readOnly, tabGroupID: self.id, reload: { [weak self] in
                guard let self, !self.disconnected else { throw MutyError("SSH connection ended.") }
                if readOnly { return try await self.performBrowserRead(read) }
                guard !self.busy else { throw MutyError("Another SFTP operation is running.") }
                self.beginOperation()
                defer { self.finishOperation(); self.refreshAfterRemovalIfNeeded() }
                return try await self.client.perform(read)
            }) { [weak self] bytes, expected in
                guard let self, !self.disconnected else { throw MutyError("SSH connection ended.") }
                guard !self.busy else { throw MutyError("Another SFTP operation is running. Try saving again when it finishes.") }
                self.beginOperation(); self.status = "Saving file…"
                defer { self.finishOperation(); self.refreshAfterRemovalIfNeeded() }
                let directory = self.remotePath
                var saved = false
                defer { if !saved { self.status = "Save not verified" } }
                let result = try await self.client.perform { client in
                    try origin.checkRoute(using: client)
                    let snapshot = try client.saveDocument(file.path, bytes: bytes, expected: expected)
                    return (snapshot, try? client.directoryListing(directory))
                }
                saved = true
                if let entries = result.1 { self.applyRemoteListing(entries) }
                else if !self.disconnected { self.showTemporaryNotice("File saved. Refresh the folder to see changes.") }
                self.status = "Saved"
                return result.0
            }
            if let existingWindow = self.editors.values.compactMap(\.window).first, let newWindow = controller.window {
                let anchor = existingWindow.tabGroup?.selectedWindow ?? existingWindow
                anchor.addTabbedWindow(newWindow, ordered: .above)
            }
            controller.jumpEndpoint = self.jumpEndpoint
            controller.onClose = { [weak self] in self?.editors[key] = nil }
            self.editors[key] = controller
            controller.showWindow(nil)
            controller.activate()
        }
        if readOnly && copyingFiles {
            Task {
                do {
                    present(try await performBrowserRead(read))
                } catch {
                    if !disconnected { showTemporaryNotice(error.localizedDescription) }
                }
            }
        } else {
            run("Opening file…", work: read, success: present)
        }
    }
    private func refreshOtherLocalPane(actingRemote: Bool) {
        guard localOnly, !disconnected else { return }
        if actingRemote {
            navigateLocal(localPath, preservingError: true, preservingSelection: true)
        } else {
            let directory = remotePath
            let message = error, lastStatus = status
            run("Refreshing…", work: { try $0.directoryListing(directory) }) { entries in
                guard self.remotePath == directory else { return }
                self.applyRemoteListing(entries)
                self.right.selection.formIntersection(Set(entries.files.map(\.id)))
                self.error = message; self.status = lastStatus
            }
        }
    }
    func createItem(_ name: String, directory: Bool, remote: Bool) async throws -> String {
        try await changeItem(.create(directory: directory), name: name, remote: remote)
    }

    func renameItem(_ file: BrowserFile, to name: String, remote: Bool, reportWarning: ((String) -> Void)? = nil) async throws -> String {
        try await changeItem(.rename(source: file.path), name: name, remote: remote, reportWarning: reportWarning)
    }

    private func changeItem(_ change: BrowserFileOperations.NameChange, name: String, remote: Bool,
                            reportWarning: ((String) -> Void)? = nil) async throws -> String {
        guard !busy, !removing, remote || !loadingLocal, !remote || !disconnected else {
            throw MutyError("Wait for the current SFTP operation to finish.")
        }
        let directory = pane(remote: remote).directory
        let parent = directory.canonicalPath
        guard !parent.isEmpty else { throw MutyError("Open a directory first.") }
        let target = try BrowserFile.join(parent, name)
        let success: String
        switch change {
        case .create(let folder):
            status = folder ? "Creating folder…" : "Creating file…"
            success = "Created " + name
        case .rename(let source):
            guard target != source else { return target }
            try requireClosedEditors(for: [source], remote: remote, action: "renaming")
            guard (source as NSString).deletingLastPathComponent == parent else {
                throw MutyError("The directory changed. Select the item again.")
            }
            status = "Renaming…"
            success = "Renamed to " + name
        }
        beginOperation(); error = nil
        func warn(_ failure: Error) {
            let warning = success + ", but could not refresh the directory: " + failure.localizedDescription
            if let reportWarning { reportWarning(warning) } else { error = warning }
        }
        var changed = false
        defer {
            finishOperation()
            if changed { refreshOtherLocalPane(actingRemote: remote) }
            refreshAfterRemovalIfNeeded()
            processTransfers()
        }
        do {
            if remote {
                try await client.perform { channel in
                    try change.performRemote(channel, in: directory, target: target, name: name)
                }
                do {
                    let listing = try await client.perform { try $0.directoryListing(parent) }
                    if !disconnected, remotePath == parent {
                        applyRemoteListing(listing)
                        right.selection = [BrowserFile.selectionID(target)]
                    }
                } catch {
                    if !disconnected, remotePath == parent { warn(error) }
                }
            } else {
                let listing = try await Task.detached(priority: .userInitiated) {
                    try change.performLocal(target: target)
                    return Result { try BrowserListingCoordinator.readLocalDirectory(parent) }
                }.value
                if localPath == parent {
                    switch listing {
                    case .success(let contents):
                        left.replaceFiles(contents.files, available: contents.available)
                        left.selection = [BrowserFile.selectionID(target)]
                    case .failure(let failure):
                        warn(failure)
                    }
                }
            }
            status = success
            changed = true
            return target
        } catch {
            status = "Failed"
            if case .rename(let source) = change, !remote || localOnly,
               let failure = error as? POSIXError, failure.code == .ENOTSUP || failure.code == .EOPNOTSUPP {
                let original = (source as NSString).lastPathComponent
                throw MutyError("“\(original)” kept its name. This volume can’t safely rename it without risking an overwrite. Try renaming it in Finder.")
            }
            throw BrowserFileOperations.itemNameError(error, name: name)
        }
    }

    func removeSelection(remote: Bool, permanently: Bool = false) {
        guard !permanently || ((localOnly || !remote) && !disconnected && !removing) else { return }
        guard remote || !loadingLocal else { return }
        guard !busy, !remote || (!removing && !disconnected) else { return }
        let files = pane(remote: remote).selectedFiles
        guard !files.isEmpty else { return }
        do { try requireClosedEditors(for: files.map(\.path), remote: remote, action: "deleting") }
        catch { self.error = error.localizedDescription; return }
        let permanent = permanently || (remote && !localOnly)
        let detail = files.map(\.name).joined(separator: "\n")
        let title = permanently ? "Delete Permanently?" : (permanent ? "Remove Remote Items?" : "Move to Trash?")
        let hasRemoteFolders = remote && !localOnly && files.contains { $0.isDirectory && !$0.isSymlink }
        guard confirm(title, detail, action: permanently ? "Delete Permanently" : (permanent ? "Remove" : "Move to Trash")) else { return }
        if permanently {
            do { try requireClosedEditors(for: files.map(\.path), remote: remote, action: "deleting") }
            catch { self.error = error.localizedDescription; return }
            run("Deleting…", localExecution: !localOnly, refreshAfter: true) { client in
                try BrowserFileOperations.deletePermanently(files, client: client)
            }
        } else if permanent {
            guard !busy, !removing, !disconnected else { return }
            do { try requireClosedEditors(for: files.map(\.path), remote: true, action: "deleting") }
            catch { self.error = error.localizedDescription; return }
            let useServerRemoval = hasRemoteFolders && client.driver != nil
            let directory = right.directory
            let elevateRemoval = sudoEnabled
            let removalPassword = elevateRemoval ? connection.sudoPasswordInMemory : nil
            let channel = connection.beginRemoval()
            error = nil
            removalError = nil
            operationID = UUID()
            removing = true
            removal = Task { [weak self, channel] in
                guard let self else { return }
                let progress = SFTPProgressSink { [weak self, weak channel] value in
                    guard let self, let channel, self.connection.removalClient === channel else { return }
                    self.removalPath = value.name
                }
                defer {
                    connection.finishRemoval(channel)
                    removal = nil
                    removing = false
                    removalPath = ""
                }
                do {
                    try await channel.perform { client in
                        try BrowserFileOperations.removeRemote(files, in: directory, client: client,
                            useServerRemoval: useServerRemoval, elevate: elevateRemoval,
                            password: removalPassword, progress: progress)
                    }
                } catch is CancellationError {
                    if channel.hasUnconfirmedSSHRemoval {
                        removalError = "SSH removal was cancelled locally. Refresh and check what remains on the server."
                        error = removalError
                    }
                } catch {
                    removalError = error.localizedDescription
                    self.error = removalError
                }
                removalNeedsRefresh = true
                refreshAfterRemovalIfNeeded()
            }
        } else {
            error = nil
            do {
                try BrowserFileOperations.trash(files)
            } catch { self.error = error.localizedDescription }
            navigateLocal(localPath, preservingError: true, recoveringMissingDirectory: localOnly)
            if localOnly {
                let message = error
                navigateRemote(remotePath, recoveringMissingDirectory: true)
                error = message
            }
        }
    }
    private func refreshAfterRemovalIfNeeded() {
        guard removalNeedsRefresh, !busy, !disconnected else { return }
        removalNeedsRefresh = false
        let message = removalError
        removalError = nil
        let directory = remotePath
        run("Refreshing…", work: { try $0.directoryListing(directory) }) { entries in
            self.applyRemoteListing(entries)
            self.right.selection = []
            self.error = message
        }
    }

    private func confirm(_ title: String, _ text: String, action: String) -> Bool {
        app?.confirm(title, text: text, action: action) ?? false
    }
    func remoteDrag(_ file: BrowserFile) -> Data {
        let selected = right.selection.contains(file.id) ? right.selectedFiles : [file]
        return (try? JSONEncoder().encode(RemoteFileDrag(browser: id, paths: selected.map(\.path)))) ?? Data()
    }
    func acceptRemoteDrag(_ data: Data) {
        guard let value = try? JSONDecoder().decode(RemoteFileDrag.self, from: data), value.browser == id else { return }
        let paths = Set(value.paths.map(BrowserFile.selectionID))
        download(right.files.filter { paths.contains($0.id) })
    }
}
struct RemoteFileDrag: Codable { let browser: UUID; let paths: [String] }
