import Observation
import Foundation
import AppKit
import Darwin

@MainActor
@Observable
final class SFTPBrowserModel {
    let id = UUID()
    let localOnly: Bool
    func copyAction(fromRemote: Bool) -> String { localOnly ? "Copy" : (fromRemote ? "Download" : "Upload") }
    let transferQueue: SFTPTransferQueue
    private let endpoint: String?
    private let endpointLabel: String?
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
    private var operationID = UUID()
    private var operationRemote = true
    private var removalID: UUID?
    var removing: Bool { removalID != nil }
    private(set) var progress: SFTPProgress?
    private(set) var moveProgress: MoveProgress?
    private var foregroundID: UUID?
    private(set) var copyingFiles = false
    @ObservationIgnored private var foreground: Task<Void, Never>?
    @ObservationIgnored private var removal: Task<Void, Never>?

    var busy: Bool { foregroundID != nil }
    func paneOperationID(remote: Bool) -> UUID? {
        guard !disconnected else { return nil }
        if remote, let removalID { return removalID }
        guard remote == operationRemote, !transferQueue.running else { return nil }
        return foregroundID
    }

    var canBrowse: Bool { !busy || copyingFiles }
    var transferStatusDismissed = false
    private let connection: BrowserConnectionLifecycle
    private var client: SFTPClient { connection.client }
    private var listings: BrowserListingCoordinator { connection.listings }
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
        if let cached {
            return cached.filter { $0.displaysAsFolder && matches($0.name) }.map(\.name)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        // Never interrupt the browser's main channel or prompt for sudo just to complete a path.
        let channel = client.linkLookupChannel(cachedPassword: connection.sudoPasswordInMemory)
        defer { channel.shutdown() }
        return try await withTaskCancellationHandler {
            try await channel.perform { client in
                let files = try client.listForBrowser(folder).files.filter { matches($0.name) }
                return try client.resolvingLinks(in: files).filter(\.displaysAsFolder).map(\.name)
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
        } onCancel: { channel.shutdown() }
    }

    func focusPath() { pathFocusRequest = UUID() }
    func focusFilter() { filterFocusRequest = UUID() }
    private(set) var status = ""
    var cleanupWarning: String?
    private(set) var moveIssue: BrowserIssue?

    var canCancelOperation: Bool { connection.canCancelOperation }
    private let loginIsRoot: Bool
    var rootPrivileges: Bool { loginIsRoot || sudoEnabled }
    var sudoEnabled: Bool { connection.sudoEnabled }
    var canSwitchSudo: Bool { !loginIsRoot && connection.canSwitch && !busy && !removing && !transferQueue.running && !transferQueue.hasPending && editors.keys.allSatisfy({ !$0.remote }) && pendingMoveCleanup == nil }
    @ObservationIgnored private var removalNeedsRefresh = false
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
    func blockedEditorPath(for message: String) -> String? {
        guard message == editorWarningMessage else { return nil }
        if let editor = blockingEditor, editor.isOpen { return editor.documentPath }
        guard let key = editorWarningKey, editors[key] != nil else { return nil }
        return key.path
    }
    func activateBlockedEditor(for message: String) {
        guard blockedEditorPath(for: message) != nil else { return }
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
    init(localOnly: Bool = false, sudoArguments: [String]? = nil, sudoPTYArguments: [String]? = nil, sudoReadyMarker: String = "R", loginIsRoot: Bool = false, client: SFTPClient, app: AppModel, sessionID: UUID, transferQueue: SFTPTransferQueue, endpoint: String? = nil, endpointLabel: String? = nil, sftpLocalPath: String? = nil, jumpEndpoint: String? = nil, temporary: Bool = false, filesProfileID: UUID? = nil, filesShowHidden: Bool? = nil) {
        self.localOnly = localOnly
        activePaneRemote = localOnly ? false : true
        self.loginIsRoot = loginIsRoot
        self.endpoint = endpoint
        self.endpointLabel = endpointLabel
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
            try self.requireClosedEditors(for: [target], remote: remote, action: "replacing")
        })
    }

    func toggleSudo() {
        let enabling = !sudoEnabled
        guard canSwitchSudo, let candidate = connection.beginSwitch(enabling: enabling) else { return }
        status = enabling ? "Starting SFTP as root…" : "Starting regular SFTP…"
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
                if let warning = await connection.finishSwitch() { cleanupWarning = warning }
                if !disconnected { status = enabling ? "SFTP · root" : "SFTP connected" }
            } catch {
                connection.abortSwitch(candidate, enabling: enabling)
                if error is CancellationError { status = "Cancelled" }
                else { right.report(error); status = "Failed" }
            }
            finishOperation()
        }
    }

    func bookmarkDestination(remote: Bool) -> String? {
        localOnly || !remote ? SFTPBookmarks.filesDestination : bookmarkDestination
    }

    func promptForBookmark(remote: Bool = false) {
        let directory = remote ? remoteNavigationPath : localPath
        let title = localOnly || !remote ? "Add Folder Bookmark" : "Add SFTP Bookmark"
        let panel = BrowserFileActionPanel(title: title, action: "Add", name: (directory as NSString).lastPathComponent)
        panel.addBookmark { [self] name in
            let localBookmark = localOnly || !remote
            guard !busy, !disconnected, let key = bookmarkDestination(remote: remote),
                  !directory.isEmpty, directory == (remote ? remoteNavigationPath : localPath) else {
                throw MutyError("Folder unavailable. Reopen the bookmark dialog.")
            }
            let store = SFTPBookmarks.shared
            let bookmarks = store.byDestination[key] ?? []
            guard !bookmarks.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                throw MutyError("A bookmark with that name already exists.")
            }
            try store.save(bookmarks + [SFTPBookmark(name: name, localPath: localPath, remotePath: remoteNavigationPath,
                                                     directoryPath: localBookmark ? directory : nil)], for: key)
            pane(remote: remote).issue = nil
        }
    }

    func removeBookmark(_ bookmark: SFTPBookmark, remote: Bool) {
        guard let bookmarkDestination = bookmarkDestination(remote: remote) else { return }
        let store = SFTPBookmarks.shared
        do {
            try store.save((store.byDestination[bookmarkDestination] ?? []).filter { $0.id != bookmark.id },
                           for: bookmarkDestination)
            pane(remote: remote).issue = nil
        } catch { pane(remote: remote).report(error) }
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
        struct LocalFailure: Error { let cause: Error }
        run("Opening bookmark…", failure: { [self] error in
            if let local = error as? LocalFailure { left.report(local.cause) }
            else { right.report(error) }
        }, work: { client in
            let local: BrowserListingCoordinator.LocalListing
            do { local = try BrowserListingCoordinator.readLocalDirectory(bookmark.localPath) }
            catch { throw LocalFailure(cause: error) }
            let path = try client.canonical(bookmark.remotePath)
            return (local, (path, try client.directoryListing(path)))
        }) { [self] local, remote in
            applyLocalDirectory(local)
            applyRemoteDirectory(remote, requested: bookmark.remotePath)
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
    private func beginOperation(id: UUID = UUID(), copying: Bool = false, remote: Bool = true) {
        operationID = id
        operationRemote = remote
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
        if !disconnected { cleanupWarning = warning }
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
    func navigateLocal(_ path: String, preferredPaths: [String] = [], historyPosition: Int? = nil,
                       preservingError: Bool = false, preservingSelection: Bool = false,
                       recoveringMissingDirectory: Bool = false, typed: Bool = false) -> Task<Void, Never>? {
        guard canBrowse else { return nil }
        let startedDuringCopy = copyingFiles
        return listings.navigateLocal(path, preferredPaths: preferredPaths, recoveringMissingDirectory: recoveringMissingDirectory) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let directory):
                let selection = self.left.selection
                self.applyLocalDirectory(directory, historyPosition: historyPosition, preservingError: preservingError)
                if preservingSelection { self.left.selection = selection.intersection(Set(directory.files.map(\.id))) }
                if startedDuringCopy, !self.copyingFiles, !self.busy, !self.disconnected {
                    self.navigateLocal(directory.path, preservingError: true, preservingSelection: true)
                }
            case .failure(let error):
                self.left.report(error, preserving: preservingError, retryPath: typed ? path : nil)
            }
        }
    }

    private func applyLocalDirectory(_ directory: (path: String, files: [BrowserFile], available: UInt64?), historyPosition: Int? = nil, preservingError: Bool = false) {
        let selection = selectionAfterAscending(from: localPath, to: directory.path, files: directory.files, remote: false)
        left.navigate(to: BrowserDirectory(canonicalPath: directory.path), historyPosition: historyPosition, preservingError: preservingError)
        transferQueue.localPath = left.directory.canonicalPath
        if let localPathPreference { UserDefaults.standard.set(directory.path, forKey: localPathPreference) }
        left.replaceFiles(directory.files, available: directory.available)
        left.selection = selection
    }
    func localHome() { navigateLocal(FileManager.default.homeDirectoryForCurrentUser.path) }
    func remoteUp() { navigateRemote(right.directory.parentPath) }
    func goRemoteHome() { navigateRemote(localOnly ? FileManager.default.homeDirectoryForCurrentUser.path : ".") }
    func enterRemoteDirectory(_ file: BrowserFile) {
        guard !localOnly, let route = try? right.directory.childPath(file.name) else { return }
        navigateRemote(file.path, logicalPath: route)
    }


    func navigateRemote(_ path: String, logicalPath: String? = nil, restoring: Bool = false,
                        historyPosition: Int? = nil, recoveringMissingDirectory: Bool = false,
                        preservingError: Bool = false, typed: Bool = false) {
        let failed: (Error) -> Void = { [right] in
            right.report($0, preserving: preservingError, retryPath: typed ? path : nil)
        }
        if copyingFiles {
            guard !disconnected else { return }
            listings.navigateDuringCopy(path, logicalPath: logicalPath, client: client, pane: right,
                apply: { [weak self] directory in
                    guard let self else { return }
                    let status = self.status
                    self.applyRemoteDirectory(directory, requested: logicalPath ?? path, historyPosition: historyPosition, preservingError: preservingError)
                    self.status = status
                },
                refresh: { [weak self] in self?.refreshRemoteFiles($0) },
                failure: failed)
            return
        }
        guard !busy, !disconnected else { return }
        listings.closeCopyListing()
        run("Loading directory…", failure: failed, work: { client in
            try BrowserListingCoordinator.readRemoteDirectory(path, logicalPath: logicalPath, client: client,
                restoring: restoring, recoveringMissingDirectory: recoveringMissingDirectory)
        }) { [weak self] value in
            self?.applyRemoteDirectory((value.0, value.1), requested: value.2,
                                       historyPosition: historyPosition, preservingError: preservingError)
        }
    }

    private func applyRemoteDirectory(_ directory: (path: String, listing: SFTPClient.BrowserListing),
                                      requested: String, historyPosition: Int? = nil, preservingError: Bool = false) {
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
        right.navigate(to: next, historyPosition: historyPosition, preservingError: preservingError)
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
        if !loadingLocal { navigateLocal(localPath, preservingError: preservingError) }
        if !disconnected, !loadingCopyDirectory { navigateRemote(remoteNavigationPath.isEmpty ? "." : remoteNavigationPath, preservingError: preservingError) }
    }

    private func startCopyBrowsing() {
        listings.startCopyBrowsing(client: client, left: left, right: right, queue: transferQueue,
            updateRemote: { [weak self] listing in
                guard let self else { return }
                right.availableBytes = listing.available
                if right.files != listing.files || skippedRemoteNames != listing.skipped {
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
                        operation: UUID = UUID(), preservingError: Bool = false, remote: Bool = true,
                        failure: ((Error) -> Void)? = nil,
                        work: @escaping (SFTPClient) throws -> T, success: @escaping (T) -> Void = { _ in }) {
        guard !busy, !disconnected else { return }
        status = title
        if copying { startCopyBrowsing() } else { listings.stopCopyBrowsing() }
        beginOperation(id: operation, copying: copying, remote: remote)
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
            } catch {
                let cancelled = error is CancellationError
                status = cancelled ? "Cancelled" : "Failed"
                if let failure { failure(error) }
                else { right.report(error, preserving: preservingError) }
            }
            if copying { await cleanStagedFilesAfterTransfer() }
            finishOperation()
            listings.stopCopyBrowsing()
            if !refreshAfter {
                refreshAfterRemovalIfNeeded()
                processTransfers()
            }
            if refreshAfter && !disconnected {
                if !loadingLocal { navigateLocal(localPath, preservingError: true) }
                if !loadingCopyDirectory { reloadRight(clearSelection: true) }
            }
        }
    }

    private func reloadRight(clearSelection: Bool = false) {
        let directory = remotePath, lastStatus = status
        run("Refreshing…", preservingError: true, work: { try $0.directoryListing(directory) }) { [self] entries in
            guard remotePath == directory else { return }
            refreshRemoteFiles(entries)
            if clearSelection { right.selection = [] }
            status = lastStatus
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
        moveIssue = nil
    }

    func retryMoveCleanup() {
        guard canRetryMoveCleanup, let move = pendingMoveCleanup else { return }
        do { try requireClosedEditors(for: [move.source], remote: move.sourceRemote) }
        catch { moveIssue = BrowserIssue(error.localizedDescription); return }
        let operation = UUID()
        let sink = progressSink(for: operation)
        let files = move.sourceSnapshot.values.filter { !$0.isDirectory }.sorted { $0.path < $1.path }
        let details = MoveProgress(files: files, sourceRemote: move.sourceRemote)
        details.register(files.map(\.path), source: move.source, target: move.target, directory: false)
        moveProgress = details
        run("Checking saved copy…", refreshAfter: true, operation: operation, remote: move.sourceRemote, failure: { error in
            if !(error is CancellationError) { self.moveIssue = BrowserIssue(error.localizedDescription) }
        }, work: { client in
            try move.retry(using: client, sink: sink, details: details)
            DispatchQueue.main.sync { [weak self] in
                self?.fileClipboard.completeMove(move.source, clipboardID: move.clipboardID)
                self?.pendingMoveCleanup = nil
                self?.moveIssue = nil
            }
        })
    }

    @discardableResult
    func copyFiles(_ ids: Set<String>, remote: Bool, cut: Bool) -> Bool {
        guard remote || !loadingLocal else { return false }
        let source = pane(remote: remote)
        source.issue = nil
        do {
            return try fileClipboard.copy(ids, from: source, remote: remote, cut: cut,
                                          validateMove: { try self.requireClosedEditors(for: $0, remote: $1) })
        } catch {
            source.report(error)
            return false
        }
    }

    func pasteFiles(remote: Bool, into folder: BrowserDirectory? = nil) {
        guard canPasteFiles else { return }
        let target = pane(remote: remote)
        let clipboard: BrowserClipboard.Snapshot
        do {
            guard let snapshot = try fileClipboard.snapshotForPaste(validateMove: { try self.requireClosedEditors(for: $0, remote: $1) }) else { return }
            clipboard = snapshot
        } catch {
            target.report(error)
            return
        }
        let source = pane(remote: clipboard.remote)
        let directory = folder ?? target.directory
        let destination = directory.canonicalPath
        guard !destination.isEmpty else { return }
        if localOnly && !clipboard.cut {
            let request: SFTPTransferRequest = remote
                ? .upload(clipboard.files.map { URL(fileURLWithPath: $0.path) }, to: destination)
                : .download(clipboard.files, to: destination)
            processTransfers(request: request, from: source)
            return
        }
        source.issue = nil
        if clipboard.cut && !localOnly && clipboard.remote != remote {
            moveProgress = MoveProgress(files: clipboard.files, sourceRemote: clipboard.remote)
        }
        let pasteID = UUID()
        var movedCount = 0
        var moveFailure: String?
        let operation = BrowserPasteOperation(
            clipboard: clipboard, directory: directory, remote: remote,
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
                self?.pendingMoveCleanup = move
                moveFailure = message
            })
        run(operation.action + "…", refreshAfter: true, copying: true, operation: pasteID, remote: remote,
            failure: { [self] error in
                let cancelled = error is CancellationError
                let cause = moveFailure ?? (cancelled ? nil : error.localizedDescription)
                var message = cause ?? ""
                if movedCount > 0 {
                    let result = cancelled ? "Move cancelled." : "Move stopped."
                    let count = movedCount == 1 ? "1 item was already moved." : "\(movedCount) items were already moved."
                    message = result + " " + count + (cause.map { "\n" + $0 } ?? "")
                }
                guard !message.isEmpty else { return }
                let issue = BrowserIssue(message, isFailure: cause != nil)
                if pendingMoveCleanup == nil { source.issue = issue }
                else { moveIssue = issue }
            }, work: operation.perform, success: { moved in
            if operation.crossPaneMove {
                let message = moved == 1 ? "Moved 1 file" : "Moved \(moved) files"
                self.transferQueue.showCompletion(owner: self.id, message: message, kind: .success)
            }
        })
    }

    private func confirmTransfer(_ paths: [String], fromRemote: Bool, move: Bool = false,
                                 perform: @escaping (BrowserDirectory) -> Void) {
        guard !paths.isEmpty, !busy, !removing, !disconnected, !remotePath.isEmpty else { return }
        let destination = pane(remote: !fromRemote).directory
        let local = localPath, remote = right.directory
        let action = move ? "Move" : copyAction(fromRemote: fromRemote)
        let direction = localOnly ? "" : (fromRemote ? " — Remote → Local" : " — Local → Remote")
        let panel = BrowserFileActionPanel(title: action + direction, action: action, paths: paths, directory: destination)
        let remoteTarget = !localOnly && !fromRemote
        let executor = remoteTarget ? client.linkLookupChannel(cachedPassword: connection.sudoPasswordInMemory)
                                    : SFTPClient(localFilesystem: true, arguments: [])
        guard let resolved = panel.chooseDirectory(destination, using: executor, remote: remoteTarget),
              !busy, !removing, !disconnected,
              local.utf8.elementsEqual(localPath.utf8),
              remote.logicalPath.utf8.elementsEqual(remoteNavigationPath.utf8),
              remote.canonicalPath.utf8.elementsEqual(remotePath.utf8) else { return }
        perform(resolved)
    }

    func moveSelection(remote: Bool) {
        guard pendingMoveCleanup == nil, !loadingLocal else { return }
        let selected = pane(remote: remote).selectedFiles
        confirmTransfer(selected.map(\.path), fromRemote: remote, move: true) { [self] destination in
            let source = pane(remote: remote)
            guard !loadingLocal, pendingMoveCleanup == nil, source.selectedFiles.map(\.id) == selected.map(\.id) else {
                source.issue = BrowserIssue("Selection changed. Start the move again.")
                return
            }
            guard copyFiles(source.selection, remote: remote, cut: true) else { return }
            pasteFiles(remote: !remote, into: destination)
        }
    }

    func uploadSelection() {
        guard !loadingLocal else { return }
        upload(left.selectedFiles.map { URL(fileURLWithPath: $0.path) })
    }
    func upload(_ files: [URL], dropped: Bool = false) {
        confirmTransfer(files.map(\.path), fromRemote: false) { [self] destination in
            processTransfers(request: .upload(files, to: destination.canonicalPath), from: dropped ? right : left, remoteDirectory: destination)
        }
    }
    func downloadSelection() { download(right.selectedFiles) }

    func download(_ files: [BrowserFile]) {
        guard !loadingLocal else { return }
        confirmTransfer(files.map(\.path), fromRemote: true) { [self] destination in
            processTransfers(request: .download(files, to: destination.canonicalPath), from: right)
        }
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
    private func processTransfers(request: SFTPTransferRequest? = nil, from source: BrowserPaneState? = nil,
                                  remoteDirectory: BrowserDirectory? = nil, only transferID: UUID? = nil) {
        guard !busy, !removing, !disconnected, !remotePath.isEmpty,
              request != nil || (transferQueue.hasPending && !transferQueue.paused &&
                                  (!transferQueue.awaitingStart || transferID != nil)) else { return }
        transferStatusDismissed = false
        let transferIDForProgress = UUID()
        startCopyBrowsing()
        if let request {
            source?.issue = nil
            switch request {
            case .upload: status = localOnly ? "Preparing copy…" : "Preparing uploads…"
            case .download: status = localOnly ? "Preparing copy…" : "Preparing downloads…"
            }
        }
        let directory = remoteDirectory ?? right.directory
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
            catch {
                // The queue stores per-item failures. Only preparation errors reach this catch.
                source?.report(error)
                status = "Failed"
            }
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
    private func performBrowserRead<T>(_ title: String, _ work: @escaping (SFTPClient) throws -> T) async throws -> T {
        guard canBrowse, !disconnected else { throw MutyError("Wait for the current SFTP operation to finish.") }
        if copyingFiles {
            let result = try await listings.readDuringCopy(client: client, work: work)
            guard !disconnected else { throw MutyError("SSH connection ended.") }
            return result
        }
        status = title
        beginOperation()
        defer { finishOperation(); refreshAfterRemovalIfNeeded() }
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
        return try await performBrowserRead("Reading properties…") { client in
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
    func cancelPermissionChange(remote: Bool) {
        // A removal can be running independently on its own channel.
        foreground?.cancel()
        if remote && !localOnly { client.cancel() }
    }

    func changePermissions(_ file: BrowserFile, permissions: UInt32, remote: Bool, directory: BrowserDirectory,
                           completion: @escaping (Result<Void, Error>) -> Void) {
        guard !file.isSymlink, permissions <= 0o7777, !busy, !disconnected else {
            completion(.failure(MutyError("Cannot change permissions right now.")))
            return
        }
        beginOperation(remote: remote)
        status = "Changing permissions…"
        foreground = Task { [self] in
            do {
                if remote && !localOnly {
                    try await client.perform { client in
                        try directory.checkRoute(using: client)
                        try client.setPermissions(file.path, permissions)
                    }
                } else {
                    try await BrowserFileOperations.changeLocalPermissions(file, permissions: permissions)
                }
                status = "Completed"
                completion(.success(()))
            } catch {
                status = error is CancellationError ? "Cancelled" : "Failed"
                completion(.failure(error))
            }
            finishOperation()
            if !disconnected {
                if !loadingLocal { navigateLocal(localPath, preservingError: true, preservingSelection: true) }
                if remote || localOnly { reloadRight() }
            }
            refreshAfterRemovalIfNeeded()
            processTransfers()
        }
    }

    func openLocalEditor(_ file: BrowserFile, readOnly: Bool, remote: Bool = false) {
        let source = pane(remote: remote)
        guard !file.isDirectory, !loadingLocal else { return }
        let path: String
        if file.isSymlink {
            guard file.linkTarget == .file else { source.showUnavailableLink(file.name); return }
            guard let resolved = realpath(file.path, nil) else {
                source.showUnavailableLink(file.name)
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
        source.issue = nil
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
                        if saved.1 { source.temporaryNotice = "Saved. The SMB share could not preserve all optional metadata." }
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
                    if let self, self.localOnly { self.navigateRemote(self.remotePath, preservingError: true) }
                    return result
                }
                if let anchor = editors.values.compactMap(\.window).first, let window = controller.window {
                    (anchor.tabGroup?.selectedWindow ?? anchor).addTabbedWindow(window, ordered: .above)
                }
                controller.onClose = { [weak self] in self?.editors[key] = nil }
                editors[key] = controller
                controller.showWindow(nil); controller.activate()
            } catch { source.report(error) }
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
                let target = try await performBrowserRead("Resolving link…") { client in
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
            } catch { if !disconnected { right.report(error) } }
        }
    }

    func openEditor(_ file: BrowserFile, readOnly: Bool, source: BrowserDirectory? = nil) {
        if localOnly { openLocalEditor(file, readOnly: readOnly, remote: true); return }
        guard !file.isDirectory, !file.isSymlink, !removing else { return }
        let key = EditorKey(path: file.path, readOnly: readOnly)
        right.issue = nil
        if let existing = editors[key] { existing.activate(); return }
        let origin = source ?? right.directory
        let read: (SFTPClient) throws -> RemoteTextSnapshot = { client in
            try origin.checkRoute(using: client)
            return try client.readDocument(file.path)
        }
        let present: (RemoteTextSnapshot) -> Void = { [weak self] snapshot in
            guard let self, !self.disconnected else { return }
            if let existing = self.editors[key] { existing.activate(); return }
            let controller = RemoteTextEditor(path: file.path, endpoint: self.endpoint, endpointLabel: self.endpointLabel,
                                              snapshot: snapshot, readOnly: readOnly, tabGroupID: self.id, reload: { [weak self] in
                guard let self, !self.disconnected else { throw MutyError("SSH connection ended.") }
                if readOnly { return try await self.performBrowserRead("Reloading file…", read) }
                guard !self.busy else { throw MutyError("Another SFTP operation is running.") }
                self.status = "Reloading file…"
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
                else if !self.disconnected { self.right.temporaryNotice = "File saved. Refresh the folder to see changes." }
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
                    present(try await performBrowserRead("Opening file…", read))
                } catch {
                    if !disconnected { right.report(error) }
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
            reloadRight()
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
        beginOperation(remote: remote)
        pane(remote: remote).issue = nil
        func warn(_ failure: Error) {
            let warning = success + ", but could not refresh the directory: " + failure.localizedDescription
            if let reportWarning { reportWarning(warning) } else { pane(remote: remote).issue = BrowserIssue(warning, isFailure: false) }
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
        let source = pane(remote: remote)
        let files = source.selectedFiles
        guard !files.isEmpty, app != nil else { return }
        let paths = files.map(\.path)
        do { try requireClosedEditors(for: paths, remote: remote, action: "deleting") }
        catch { source.report(error); return }
        let remoteRemoval = remote && !localOnly
        let action = permanently ? "Delete Permanently" : (remoteRemoval ? "Remove" : "Move to Trash")
        let panel = BrowserFileActionPanel(title: remoteRemoval ? "Remove Remote Items" : action, action: action, paths: paths)
        guard panel.run() == .alertFirstButtonReturn else { return }
        source.issue = nil
        do { try requireClosedEditors(for: paths, remote: remote, action: "deleting") }
        catch { source.report(error); return }
        if permanently {
            run("Deleting…", localExecution: !localOnly, refreshAfter: true, remote: remote, failure: { source.report($0) }) { client in
                try BrowserFileOperations.deletePermanently(files, client: client)
            }
        } else if remoteRemoval {
            guard !busy, !removing, !disconnected else { return }
            let useServerRemoval = client.driver != nil && files.contains { $0.isDirectory && !$0.isSymlink }
            let directory = right.directory
            let elevateRemoval = sudoEnabled
            let removalPassword = elevateRemoval ? connection.sudoPasswordInMemory : nil
            let channel = connection.beginRemoval()
            operationID = UUID()
            removalID = operationID
            removal = Task { [weak self, channel] in
                guard let self else { return }
                let progress = SFTPProgressSink { [weak self, weak channel] value in
                    guard let self, let channel, self.connection.removalClient === channel else { return }
                    self.removalPath = value.name
                }
                defer {
                    connection.finishRemoval(channel)
                    removal = nil
                    removalID = nil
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
                        source.issue = BrowserIssue("SSH removal was cancelled locally. Refresh and check what remains on the server.", isFailure: false)
                    }
                } catch {
                    source.report(error)
                }
                removalNeedsRefresh = true
                refreshAfterRemovalIfNeeded()
            }
        } else {
            do {
                try BrowserFileOperations.trash(files)
            } catch { source.report(error) }
            navigateLocal(localPath, preservingError: true, recoveringMissingDirectory: localOnly)
            if localOnly {
                navigateRemote(remotePath, recoveringMissingDirectory: true, preservingError: true)
            }
        }
    }
    private func refreshAfterRemovalIfNeeded() {
        guard removalNeedsRefresh, !busy, !disconnected else { return }
        removalNeedsRefresh = false
        reloadRight(clearSelection: true)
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
