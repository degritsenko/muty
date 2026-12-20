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
    private let sessionID: UUID
    let bookmarkDestination: String?
    let left = BrowserPaneState(path: FileManager.default.homeDirectoryForCurrentUser.path)
    let right = BrowserPaneState(path: "")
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
    private(set) var operationID = UUID()
    private(set) var silentOperationID: UUID?
    var transferStatusDismissed = false
    private(set) var busy = false { didSet { if busy && !oldValue { operationID = UUID() } } }
    private(set) var copyingFiles = false {
        didSet {
            if copyingFiles { startCopyBrowsing() }
            else {
                copyRefreshJob?.cancel(); copyRefreshJob = nil
                if !loadingCopyDirectory { closeCopyListing() }
            }
        }
    }
    var canBrowse: Bool { !busy || copyingFiles }
    private(set) var loadingCopyDirectory = false
    @ObservationIgnored private var copyRefreshJob: Task<Void, Never>?
    private let linkLookup = RemoteLinkResolver()
    @ObservationIgnored private var copyListingJob: Task<Void, Never>?
    @ObservationIgnored private var copyListingClient: SFTPClient?
    @ObservationIgnored private var navigationClient: SFTPClient?
    @ObservationIgnored private var copyDirectoryRequest = UUID()
    private(set) var disconnected = false
    var activePaneRemote = true
    private(set) var paneFocusRequest = UUID()
    func openLocalShell(in directory: String) {
        guard localOnly, !directory.isEmpty else { return }
        app?.openLocalShell(in: directory)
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
    func focusPath() { pathFocusRequest = UUID() }
    func focusFilter() { filterFocusRequest = UUID() }
    private(set) var progress: SFTPProgress?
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

    @ObservationIgnored private var client: SFTPClient
    @ObservationIgnored private var sudoPasswordInMemory: String?
    @ObservationIgnored private var cleanupPassword: String?
    @ObservationIgnored private var sudoPrompt: NSAlert?
    @ObservationIgnored private var switchingClient: SFTPClient?
    private var channelCleanup: Task<[String], Never>?
    private var previousChannelCleanup: Task<[String], Never>?
    var canCancelOperation: Bool { channelCleanup == nil && previousChannelCleanup == nil }
    private let normalClient: SFTPClient
    private let sudoArguments: [String]?
    private let sudoPTYArguments: [String]?
    private let sudoReadyMarker: String
    private let loginIsRoot: Bool
    var rootPrivileges: Bool { loginIsRoot || sudoEnabled }
    private(set) var sudoEnabled = false
    var canSwitchSudo: Bool { !loginIsRoot && sudoArguments != nil && !busy && !loadingCopyDirectory && !disconnected && !removing && !transferQueue.running && !transferQueue.hasPending && editors.keys.allSatisfy({ !$0.remote }) && pendingMoveCleanup == nil }
    @ObservationIgnored private var job: Task<Void, Never>?
    private(set) var loadingLocal = false
    @ObservationIgnored private var localListingJob: Task<Void, Never>?
    @ObservationIgnored private var localListingRequest = UUID()
    @ObservationIgnored private var removalJob: Task<Void, Never>?
    @ObservationIgnored private var removalClient: SFTPClient?
    @ObservationIgnored private var removalNeedsRefresh = false
    @ObservationIgnored private var removalError: String?
    private(set) var removing = false { didSet { if removing && !oldValue { operationID = UUID() } } }
    private(set) var removalPath = ""
    private struct EditorKey: Hashable {
        let path: String
        let readOnly: Bool
        var remote = true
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
    var visibleLocal: [BrowserFile] { left.files.filter { showHidden || !$0.name.hasPrefix(".") } }
    var visibleRemote: [BrowserFile] { right.files.filter { showHidden || !$0.name.hasPrefix(".") } }
    init(localOnly: Bool = false, sudoArguments: [String]? = nil, sudoPTYArguments: [String]? = nil, sudoReadyMarker: String = "R", loginIsRoot: Bool = false, client: SFTPClient, app: AppModel, sessionID: UUID, transferQueue: SFTPTransferQueue, endpoint: String? = nil, jumpEndpoint: String? = nil, temporary: Bool = false, filesProfileID: UUID? = nil, filesShowHidden: Bool? = nil) {
        self.localOnly = localOnly
        activePaneRemote = localOnly ? false : true
        self.loginIsRoot = loginIsRoot
        self.endpoint = endpoint
        self.jumpEndpoint = jumpEndpoint
        let bookmarkScope = temporary ? "quick-connect" : (filesProfileID ?? sessionID).uuidString
        bookmarkDestination = localOnly ? SFTPBookmarks.filesDestination
            : endpoint.map { bookmarkScope + "|" + String($0.count) + ":" + $0 + (jumpEndpoint ?? "") }
        self.normalClient = client; self.sudoArguments = sudoArguments
        self.sudoPTYArguments = sudoPTYArguments
        self.sudoReadyMarker = sudoReadyMarker
        self.client = client; self.app = app; self.sessionID = sessionID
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
        transferQueue.attach(owner: id, executor: SFTPTransferAdapter(client: client, localOnly: localOnly, validateDestination: { [weak self] target in
            guard let self, self.localOnly else { return }
            do { try self.requireClosedEditors(for: [target], remote: false, action: "replacing") }
            catch { self.error = error.localizedDescription; throw error }
        }), privilege: loginIsRoot ? .root : .user)
        let saved = UserDefaults.standard.string(forKey: "sftp-local-" + sessionID.uuidString)
        navigateLocal(transferQueue.localPath ?? saved ?? localPath)
    }
    func toggleSudo() {
        guard canSwitchSudo, let sudoArguments else { return }
        let enabling = !sudoEnabled
        let candidate = enabling ? SFTPClient(arguments: sudoArguments, driver: normalClient.driver, sudoPTYArguments: sudoPTYArguments, sudoReadyMarker: sudoReadyMarker, sudoPassword: { [weak self] rejected in
            DispatchQueue.main.sync {
                guard let self, !self.disconnected else { return nil }
                if rejected { self.sudoPasswordInMemory = nil }
                if let password = self.sudoPasswordInMemory { return password }
                let alert = NSAlert()
                alert.messageText = "SFTP sudo authentication"
                alert.informativeText = "Enter your remote user's sudo password. If prompted again, the previous password was not accepted."
                alert.addButton(withTitle: "Continue")
                alert.addButton(withTitle: "Cancel")
                self.sudoPrompt = alert
                defer { self.sudoPrompt = nil }
                let field = PasswordInput(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
                field.placeholderString = "Sudo password"
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
                guard alert.runWithoutAnimation() == .alertFirstButtonReturn, !self.disconnected else { return nil }
                self.sudoPasswordInMemory = field.stringValue
                return self.sudoPasswordInMemory
            }
        }) : normalClient.independentChannel()
        linkLookup.cancel()
        switchingClient = candidate
        busy = true; error = nil; status = enabling ? "Starting SFTP as root…" : "Starting regular SFTP…"
        let directory = remotePath
        job = Task { [weak self] in
            guard let self else { candidate.shutdown(); return }
            do {
                let result = try await candidate.perform { channel in
                    let path: String
                    do { path = try channel.canonical(directory.isEmpty ? "." : directory); return (path, try channel.directoryListing(path)) }
                    catch { let home = try channel.canonical("."); return (home, try channel.directoryListing(home)) }
                }
                try Task.checkCancellation()
                guard !disconnected else { throw CancellationError() }
                let previousClient = client
                let previousPassword = sudoPasswordInMemory
                transferQueue.attach(owner: id, executor: SFTPTransferAdapter(client: candidate), privilege: enabling ? .root : .user)
                client = candidate
                sudoEnabled = enabling
                if !enabling { sudoPasswordInMemory = nil }
                applyRemoteDirectory(result, requested: result.0 == directory ? remoteNavigationPath : result.0)
                status = "Finishing previous SFTP channel…"
                let cleanup = Task { await previousClient.closeAndCleanStagedFiles(cleanupPassword: previousPassword) }
                previousChannelCleanup = cleanup
                let remaining = await cleanup.value
                if !disconnected {
                    previousChannelCleanup = nil
                    if !remaining.isEmpty { self.error = Self.incompleteCleanup(remaining) }
                }
                if !disconnected { status = enabling ? "SFTP · root" : "SFTP connected" }
            } catch is CancellationError { candidate.shutdown(); if enabling { sudoPasswordInMemory = nil }; status = "Cancelled" }
            catch { candidate.shutdown(); if enabling { sudoPasswordInMemory = nil }; self.error = error.localizedDescription; status = "Failed" }
            switchingClient = nil
            busy = false; job = nil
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
        localListingJob?.cancel()
        localListingRequest = UUID()
        loadingLocal = false
        linkLookup.cancel()
        run("Opening bookmark…", work: { client in
            let local = try Self.readLocalDirectory(bookmark.localPath)
            let path = try client.canonical(bookmark.remotePath)
            return (local, (path, try client.directoryListing(path)))
        }) { [weak self] value in
            self?.applyLocalDirectory(value.0)
            self?.applyRemoteDirectory(value.1, requested: bookmark.remotePath)
        }
    }

    func start() {
        if remotePath.isEmpty && !busy && !disconnected {
            let saved = UserDefaults.standard.string(forKey: "sftp-remote-" + sessionID.uuidString)
            let initialPath = localOnly
                ? transferQueue.remotePath ?? saved ?? FileManager.default.homeDirectoryForCurrentUser.path
                : "."
            navigateRemote(initialPath, restoring: true)
        }
    }
    func disconnect(preserveCleanupPassword: Bool = false) {
        if preserveCleanupPassword { cleanupPassword = sudoPasswordInMemory }
        disconnected = true
        linkLookup.cancel()
        copyingFiles = false; closeCopyListing()
        localListingJob?.cancel()
        localListingRequest = UUID()
        loadingLocal = false
        sudoPasswordInMemory = nil
        if let sudoPrompt { NSApp.stopModal(withCode: .abort); sudoPrompt.window.orderOut(nil) }
        switchingClient?.shutdown()
        transferQueue.detach(owner: id)
        job?.cancel()
        removalJob?.cancel()
        removalClient?.shutdown()
        client.shutdown()
        editors.filter { $0.key.remote && !localOnly }.values.forEach { $0.connectionEnded() }
    }
    func finishForQuit() async {
        let password = cleanupPassword ?? sudoPasswordInMemory
        cleanupPassword = nil
        disconnected = true
        linkLookup.cancel()
        copyingFiles = false; closeCopyListing()
        localListingJob?.cancel()
        localListingRequest = UUID()
        loadingLocal = false
        sudoPasswordInMemory = nil
        if let sudoPrompt { NSApp.stopModal(withCode: .abort); sudoPrompt.window.orderOut(nil) }
        switchingClient?.shutdown()
        transferQueue.detach(owner: id)
        job?.cancel()
        removalJob?.cancel()
        removalClient?.shutdown()
        if localOnly {
            if !(await client.finishLocalShutdown()) {
                app?.reportCleanupError("Files is still waiting for a filesystem operation. If you quit now, a temporary .muty-copy folder or file may remain at the destination.")
            }
            return
        }
        // Interrupt the long cleanup, then retry only outstanding items with the shutdown timeout.
        channelCleanup?.cancel()
        _ = await channelCleanup?.value
        let previous = await previousChannelCleanup?.value ?? []
        previousChannelCleanup = nil
        let current = await client.closeAndCleanStagedFiles(cleanupPassword: password)
        let remaining = previous + current
        if !remaining.isEmpty { app?.reportCleanupError(Self.incompleteCleanup(remaining)) }
    }

    @discardableResult
    private func cleanStagedFilesAfterTransfer() async -> Bool {
        guard !localOnly, !disconnected else { return true }
        let client = client
        let password = sudoPasswordInMemory
        let cleanup = Task { await client.cleanStagedFiles(cleanupPassword: password, whileConnected: true) }
        channelCleanup = cleanup
        let remaining = await cleanup.value
        channelCleanup = nil
        if !remaining.isEmpty && !disconnected {
            let warning = Self.incompleteCleanup(remaining)
            error = error.map { $0 + "\n\n" + warning } ?? warning
        }
        return remaining.isEmpty
    }

    private static func incompleteCleanup(_ paths: [String]) -> String {
        "Could not remove \(paths.count) temporary SFTP items:\n" + paths.prefix(8).joined(separator: "\n")
    }
    func cancel() {
        guard canCancelOperation else { return }
        if let switchingClient {
            job?.cancel()
            switchingClient.cancel()
            return
        }
        transferQueue.cancel(owner: id)
        job?.cancel(); client.cancel()
        removalJob?.cancel(); removalClient?.cancel()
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
    func navigateLocal(_ path: String, historyPosition: Int? = nil, preservingError: Bool = false, preservingSelection: Bool = false, recoveringMissingDirectory: Bool = false) -> Task<Void, Never>? {
        guard canBrowse else { return nil }
        if !preservingError { error = nil }
        localListingJob?.cancel()
        let request = UUID()
        localListingRequest = request
        loadingLocal = true
        let startedDuringCopy = copyingFiles
        localListingJob = Task { [weak self] in
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try Self.readDirectory(path, recoveringMissingDirectory: recoveringMissingDirectory, using: { try Self.readLocalDirectory($0) })
                }
                let directory = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard let self, self.localListingRequest == request else { return }
                let previousError = self.error
                let selection = self.left.selection
                self.applyLocalDirectory(directory, historyPosition: historyPosition)
                if preservingSelection { self.left.selection = selection.intersection(Set(directory.files.map(\.id))) }
                self.error = previousError
                self.loadingLocal = false
                self.localListingJob = nil
                if startedDuringCopy, !self.copyingFiles, !self.busy, !self.disconnected {
                    self.navigateLocal(directory.path, preservingError: true, preservingSelection: true)
                }
            } catch is CancellationError {
            } catch {
                guard let self, self.localListingRequest == request else { return }
                if !preservingError && self.error == nil { self.error = error.localizedDescription }
                self.loadingLocal = false
                self.localListingJob = nil
            }
        }
        return localListingJob
    }

    nonisolated private static func readDirectory<T>(_ path: String, recoveringMissingDirectory: Bool, using read: (String) throws -> T) throws -> T {
        var candidate = path
        while true {
            do {
                return try read(candidate)
            } catch {
                let failure = error as NSError
                let missing = (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT))
                    || (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError)
                let parent = (candidate as NSString).deletingLastPathComponent
                guard recoveringMissingDirectory, missing, !parent.isEmpty, parent != candidate else { throw error }
                candidate = parent
            }
        }
    }

    nonisolated private static func readLocalDirectory(_ path: String, includeDotEntries: Bool = false) throws -> (path: String, files: [BrowserFile], available: UInt64?) {
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true).resolvingSymlinksInPath()
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path) + (includeDotEntries ? [".", ".."] : [])
        let entries = try names.compactMap { name -> BrowserFile? in
            try Task.checkCancellation()
            let path = name == "." || name == ".." ? url.appendingPathComponent(name).path : try BrowserFile.join(url.path, name)
            guard let attrs = try SFTPClient.localAttributes(path) else { return nil }
            let metadata = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
            return BrowserFile(name: name, path: path, isDirectory: attrs.isDirectory, isSymlink: attrs.isSymlink,
                               size: attrs.size, modified: attrs.modified, localIdentity: attrs.localIdentity,
                               ownerName: metadata[.ownerAccountName] as? String,
                               groupName: metadata[.groupOwnerAccountName] as? String,
                               permissions: attrs.permissions, owner: attrs.owner, group: attrs.group,
                               linkCount: (metadata[.referenceCount] as? NSNumber)?.uint64Value).resolvingLocalLink()
        }
        return (url.path, BrowserFile.sorted(entries), SFTPClient.localAvailableBytes(url.path))
    }

    private func applyLocalDirectory(_ directory: (path: String, files: [BrowserFile], available: UInt64?), historyPosition: Int? = nil) {
        let selection = selectionAfterAscending(from: localPath, to: directory.path, files: directory.files, remote: false)
        left.navigate(to: BrowserDirectory(canonicalPath: directory.path), historyPosition: historyPosition)
        transferQueue.localPath = left.directory.canonicalPath
        UserDefaults.standard.set(directory.path, forKey: "sftp-local-" + sessionID.uuidString)
        left.replaceFiles(directory.files, available: directory.available)
        left.selection = selection
        error = nil
    }
    func localUp() { navigateLocal(left.directory.parentPath) }
    func localHome() { navigateLocal(FileManager.default.homeDirectoryForCurrentUser.path) }
    func remoteUp() { navigateRemote(right.directory.parentPath) }
    func goRemoteHome() { navigateRemote(localOnly ? FileManager.default.homeDirectoryForCurrentUser.path : ".") }
    func enterRemoteDirectory(_ file: BrowserFile) {
        guard !localOnly, let route = try? right.directory.childPath(file.name) else { return }
        navigateRemote(file.path, logicalPath: route)
    }


    func navigateRemote(_ path: String, logicalPath: String? = nil, restoring: Bool = false, historyPosition: Int? = nil, recoveringMissingDirectory: Bool = false) {
        if copyingFiles {
            browseRemoteDuringCopy(path, logicalPath: logicalPath, historyPosition: historyPosition)
            return
        }
        guard !busy, !disconnected else { return }
        linkLookup.cancel()
        closeCopyListing()
        run("Loading directory…", work: { client in
            do {
                return try Self.readDirectory(path.isEmpty ? "." : path, recoveringMissingDirectory: recoveringMissingDirectory) { candidate in
                    let canonical = try BrowserDirectory.resolveDirectory(candidate, route: logicalPath, client: client)
                    return (canonical, try client.directoryListing(canonical), logicalPath ?? candidate)
                }
            } catch is SFTPStatus where restoring && path != "." {
                let home = try client.canonical(".")
                return (home, try client.directoryListing(home), home)
            }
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
        UserDefaults.standard.set(directory.path, forKey: "sftp-remote-" + sessionID.uuidString)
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
        linkLookup.resolve(listing.files, client: client, cachedPassword: sudoPasswordInMemory) { [weak self] resolved in
            guard let self, !self.disconnected else { return }
            self.right.applyResolvedLinks(resolved, forRevision: revision)
        }
    }

    func refreshWatchedDirectory(_ path: String, remote: Bool, canApply: () -> Bool) async -> Bool {
        guard canApply() else { return false }
        let request = localListingRequest
        let operation = operationID
        let worker = Task.detached(priority: .utility) { try Self.readLocalDirectory(path) }
        let result = await withTaskCancellationHandler {
            await worker.result
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return true }
        guard canApply(), request == localListingRequest, operation == operationID else { return false }
        guard case let .success(directory) = result, directory.path == path else { return true }
        var ids = Set(directory.files.map(\.id))
        // The table adds this row itself, so it is absent from the filesystem listing.
        if path != "/" { ids.insert(BrowserFile.selectionID((path as NSString).deletingLastPathComponent)) }
        let state = pane(remote: remote)
        state.availableBytes = directory.available
        guard state.files != directory.files else { return true }
        state.selection.formIntersection(ids)
        if remote {
            applyRemoteListing((directory.files, 0, directory.available))
        } else {
            state.replaceFiles(directory.files, available: directory.available)
        }
        return true
    }

    func refresh(preservingError: Bool = false) {
        guard !busy else { return }
        let message = preservingError ? error : nil
        if !loadingLocal { navigateLocal(localPath, preservingError: preservingError) }
        if !disconnected, !loadingCopyDirectory { navigateRemote(remoteNavigationPath.isEmpty ? "." : remoteNavigationPath) }
        if preservingError { error = message }
    }

    private struct CopyListingStamp: Sendable {
        let request: UUID
        let modified: Date?
        let listedAt = ContinuousClock.now

        func needsListing(_ current: Date?) -> Bool {
            // SFTP v3 timestamps have second precision. In-place writes may
            // also leave the directory timestamp unchanged.
            current != modified || listedAt.duration(to: .now) >= .seconds(5)
        }
    }

    private func startCopyBrowsing() {
        copyRefreshJob?.cancel()
        copyRefreshJob = Task { [weak self] in
            guard let self else { return }
            async let local: Void = self.refreshDuringCopy(remote: false)
            async let remote: Void = self.refreshDuringCopy(remote: true)
            _ = await (local, remote)
        }
    }

    private func refreshDuringCopy(remote: Bool) async {
        var stamp: CopyListingStamp?
        while copyingFiles && !disconnected {
            let count = pane(remote: remote).files.count
            do { try await Task.sleep(for: .seconds(count >= 1000 ? 3 : 1)) }
            catch { return }
            guard !Task.isCancelled, copyingFiles, !disconnected else { return }
            // A paused transfer makes no progress, but keep navigation available.
            if transferQueue.paused { continue }
            let path = remote ? remotePath : localPath
            guard !path.isEmpty, !(remote ? loadingCopyDirectory : loadingLocal) else { continue }
            let request = remote ? copyDirectoryRequest : localListingRequest
            let previous = stamp?.request == request ? stamp : nil
            do {
                if remote {
                    let (modified, listing) = try await browsingChannel().perform { channel in
                        let modified = try? channel.attributes(path)?.modified
                        let listing = previous?.needsListing(modified) == false ? nil : try channel.directoryListing(path)
                        return (modified, listing)
                    }
                    guard !Task.isCancelled, copyDirectoryRequest == request, remotePath == path,
                          let listing else { continue }
                    stamp = CopyListingStamp(request: request, modified: modified)
                    right.availableBytes = listing.available
                    // STAT enrichment is not part of the server's directory snapshot.
                    let unchanged = right.files.elementsEqual(listing.files) { displayed, fresh in
                        var entry = displayed
                        entry.linkTarget = nil
                        return entry == fresh
                    }
                    if !unchanged || skippedRemoteNames != listing.skipped {
                        applyRemoteListing(listing)
                        right.selection.formIntersection(Set(listing.files.map(\.id)))
                    }
                } else {
                    let modified = await Task.detached(priority: .utility) {
                        try? SFTPClient.localAttributes(path)?.modified
                    }.value
                    guard !Task.isCancelled, request == localListingRequest,
                          previous?.needsListing(modified) != false else { continue }
                    let applied = await refreshWatchedDirectory(path, remote: false) {
                        self.copyingFiles && !self.loadingLocal && !self.disconnected && self.localPath == path
                    }
                    if applied { stamp = CopyListingStamp(request: request, modified: modified) }
                }
            } catch is CancellationError { return }
            catch { stamp = nil }
        }
    }

    @ObservationIgnored private var pendingCopyReads = 0

    private func browsingChannel() -> SFTPClient {
        if let channel = copyListingClient { return channel }
        let channel = client.independentChannel()
        copyListingClient = channel
        return channel
    }

    private func closeCopyListing() {
        copyDirectoryRequest = UUID()
        copyListingJob?.cancel(); copyListingJob = nil
        navigationClient?.shutdown(); navigationClient = nil
        loadingCopyDirectory = false
        guard disconnected || pendingCopyReads == 0 else { return }
        copyListingClient?.shutdown(); copyListingClient = nil
    }

    private func browseRemoteDuringCopy(_ path: String, logicalPath: String?, historyPosition: Int? = nil) {
        guard !disconnected else { return }
        linkLookup.cancel()
        // Only navigation owns this channel. Preview reads and refreshes can continue independently.
        if let copyListingJob {
            copyListingJob.cancel()
            navigationClient?.shutdown()
            navigationClient = nil
        }
        let channel = navigationClient ?? client.independentChannel()
        navigationClient = channel
        let request = UUID(); copyDirectoryRequest = request
        loadingCopyDirectory = true
        copyListingJob = Task { [weak self] in
            do {
                let directory = try await channel.perform { channel in
                    let canonical = try BrowserDirectory.resolveDirectory(path.isEmpty ? "." : path, route: logicalPath, client: channel)
                    return (path: canonical, listing: try channel.directoryListing(canonical))
                }
                try Task.checkCancellation()
                guard let self, self.copyDirectoryRequest == request, !self.disconnected else { return }
                let status = self.status, error = self.error
                self.applyRemoteDirectory(directory, requested: logicalPath ?? path, historyPosition: historyPosition)
                self.status = status; self.error = error
            } catch is CancellationError { }
            catch {
                if let self, self.copyDirectoryRequest == request, !self.disconnected {
                    self.error = error.localizedDescription
                }
            }
            guard let self, self.copyDirectoryRequest == request else { return }
            if !self.copyingFiles, !self.disconnected {
                // Finish on this read-only channel; never start another busy operation
                // after the copy has already completed or clear its error.
                let finalPath = self.remotePath
                do {
                    let listing = try await channel.perform { try $0.directoryListing(finalPath) }
                    guard self.copyDirectoryRequest == request, !self.disconnected else { return }
                    if self.remotePath == finalPath {
                        self.applyRemoteListing(listing)
                        self.right.selection.formIntersection(Set(listing.files.map(\.id)))
                    }
                } catch { }
            }
            guard self.copyDirectoryRequest == request else { return }
            self.loadingCopyDirectory = false; self.copyListingJob = nil
            if !self.copyingFiles {
                self.closeCopyListing()
            }
        }
    }
    private func run<T>(_ title: String, refreshAfter: Bool = false, copying: Bool = false,
                        interruptedMoveCount: (() -> Int)? = nil,
                        work: @escaping (SFTPClient) throws -> T, success: @escaping (T) -> Void = { _ in }) {
        guard !busy, !disconnected else { return }
        busy = true; progress = nil; error = nil; status = title
        copyingFiles = copying
        job = Task { [weak self] in
            guard let self else { return }
            do {
                let value = try await client.perform(work)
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
            busy = false; copyingFiles = false; progress = nil; job = nil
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
        let sink = SFTPProgressSink { [weak self] in self?.progress = $0 }
        run("Removing move source…", refreshAfter: true, work: { client in
            try move.retry(using: client) { path in
                sink.update(name: "Removing… " + path, bytes: 1, total: nil)
            }
            DispatchQueue.main.sync { [weak self] in
                self?.fileClipboard.completeMove(move.source, clipboardID: move.clipboardID)
                self?.pendingMoveCleanup = nil
            }
        })
    }

    private func validateMove(_ paths: [String], remote: Bool) throws {
        try requireClosedEditors(for: paths, remote: remote)
    }

    @discardableResult
    func copyFiles(_ ids: Set<String>, remote: Bool, cut: Bool) -> Bool {
        guard remote || !loadingLocal else { return false }
        do {
            return try fileClipboard.copy(ids, from: pane(remote: remote), remote: remote, cut: cut,
                                          validateMove: validateMove)
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func pasteFiles(remote: Bool, confirmMoveConflicts: Bool = false) {
        guard canPasteFiles else { return }
        let clipboard: BrowserClipboard.Snapshot
        do {
            guard let snapshot = try fileClipboard.snapshotForPaste(validateMove: validateMove) else { return }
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
        var movedCount = 0
        let operation = BrowserPasteOperation(
            clipboard: clipboard, directory: pane(remote: remote).directory, remote: remote,
            localOnly: localOnly, confirmMoveConflicts: confirmMoveConflicts,
            sink: SFTPProgressSink { [weak self] in self?.progress = $0 },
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
        run(operation.action + "…", refreshAfter: true, copying: true,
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
        let destination = remote ? localPath : remotePath
        let destinationTitle = copyDestinationTitle(remote: !remote)
        let names = selected.map(\.name).joined(separator: "\n")
        guard confirm("Move to " + destinationTitle + "?", names + "\n\nDestination: " + destination, action: "Move"),
              destination == (remote ? localPath : remotePath) else { return }
        error = nil
        guard copyFiles(selection, remote: remote, cut: true) else { return }
        pasteFiles(remote: !remote, confirmMoveConflicts: localOnly)
    }

    func uploadSelection() {
        guard !loadingLocal else { return }
        upload(left.selectedFiles.map { URL(fileURLWithPath: $0.path) })
    }
    func upload(_ files: [URL]) {
        guard !files.isEmpty, !busy, !removing, !disconnected, !remotePath.isEmpty else { return }
        let destination = remotePath
        guard confirm(localOnly ? "Copy to Right?" : "Copy to Remote?", files.map(\.lastPathComponent).joined(separator: "\n") + "\n\nDestination: " + destination, action: "Copy") else { return }
        processTransfers(request: .upload(files, to: destination))
    }
    func downloadSelection() { download(right.selectedFiles) }

    func download(_ files: [BrowserFile]) {
        guard !loadingLocal else { return }
        guard !files.isEmpty, !busy, !removing, !disconnected else { return }
        let destination = localPath
        guard confirm(localOnly ? "Copy to Left?" : "Copy to Local?", files.map(\.name).joined(separator: "\n") + "\n\nDestination: " + destination, action: "Copy") else { return }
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
        busy = true; copyingFiles = true; progress = nil
        if let request {
            error = nil
            switch request {
            case .upload: status = localOnly ? "Preparing copy to Right…" : "Preparing uploads…"
            case .download: status = localOnly ? "Preparing copy to Left…" : "Preparing downloads…"
            }
        }
        let route = remoteNavigationPath
        job = Task { [self] in
            var skippedOnCompletion: Int?
            do {
                if case let .upload(_, target) = request, !localOnly, !route.utf8.elementsEqual(target.utf8) {
                    try await client.perform { try BrowserDirectory.checkRoute(route, expected: target, client: $0) }
                    try Task.checkCancellation()
                }
                try await transferQueue.run(owner: id, request: request, only: transferID,
                    resolveConflict: { BrowserTransferConflicts.resolveConflict($0, localOnly: self.localOnly) },
                    progress: { [weak self] value in
                        if self?.localOnly == true { self?.progress = value }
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
            busy = false; copyingFiles = false; progress = nil; job = nil
            if removalNeedsRefresh { refreshAfterRemovalIfNeeded() }
            else if !disconnected { refresh(preservingError: true) }
        }
    }
    func currentPermissions(_ file: BrowserFile) async throws -> String {
        guard !busy, !disconnected else { throw MutyError("Wait for the current SFTP operation to finish.") }
        busy = true; defer { busy = false; refreshAfterRemovalIfNeeded() }
        let mode = try await client.perform { client -> UInt32 in
            try client.validateDirectoryAncestors(file.path)
            guard let attributes = try client.attributes(file.path), !attributes.isSymlink, let mode = attributes.permissions else { throw MutyError("Permissions are unavailable.") }
            return mode & 0o7777
        }
        return String(format: "%04o", mode)
    }
    private func performBrowserRead<T>(_ work: @escaping (SFTPClient) throws -> T) async throws -> T {
        guard canBrowse, !disconnected else { throw MutyError("Wait for the current SFTP operation to finish.") }
        if copyingFiles {
            // The transfer can finish while this read is queued behind a directory listing.
            pendingCopyReads += 1
            defer {
                pendingCopyReads -= 1
                if !copyingFiles && !loadingCopyDirectory { closeCopyListing() }
            }
            let result = try await browsingChannel().perform(work)
            guard !disconnected else { throw MutyError("SSH connection ended.") }
            return result
        }
        busy = true; defer { busy = false; refreshAfterRemovalIfNeeded() }
        return try await client.perform(work)
    }

    func properties(_ file: BrowserFile, remote: Bool = true) async throws -> (file: BrowserFile, attributes: SFTPAttributes, target: String?) {
        if !remote && !localOnly {
            return try await Task.detached {
                guard file.isSymlink, let attrs = try SFTPClient.localAttributes(file.path), attrs.isSymlink else {
                    throw MutyError("The symbolic link changed. Refresh the directory.")
                }
                return (file, attrs, try? FileManager.default.destinationOfSymbolicLink(atPath: file.path))
            }.value
        }
        let resolveLocalNames = localOnly
        return try await performBrowserRead { client in
            try client.validateDirectoryAncestors(file.path)
            guard let attributes = try client.attributes(file.path), attributes.isSymlink == file.isSymlink else {
                throw MutyError("Properties are unavailable for this file.")
            }
            var file = file
            if resolveLocalNames,
               let metadata = try? FileManager.default.attributesOfItem(atPath: file.path) {
                file.ownerName = metadata[.ownerAccountName] as? String
                file.groupName = metadata[.groupOwnerAccountName] as? String
            }
            var target: String?
            if attributes.isSymlink {
                do { target = try client.linkDestination(file.path) }
                catch is SFTPStatus { target = nil }
            }
            return (file, attributes, target)
        }
    }
    func changePermissions(_ file: BrowserFile, mode: String) {
        guard !file.isSymlink else { return }
        guard let permissions = UInt32(mode, radix: 8), permissions <= 0o7777 else { error = "Enter Unix permissions in octal, for example 0644."; return }
        let route = localOnly ? nil : remoteNavigationPath
        run("Changing permissions…", refreshAfter: true, work: { client in
            try BrowserFileOperations.changePermissions(file, permissions: permissions, route: route, client: client)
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
                        result = try await Task.detached { try LocalTextDocument.save(path, bytes: bytes, expected: expected) }.value
                    } catch {
                        guard let self, self.localOnly, AdministratorSave.canRetry(error, expected: expected) else { throw error }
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

    func previewRemoteLink(_ file: BrowserFile) {
        guard !localOnly, file.isSymlink, file.linkTarget == .file else { return }
        Task {
            do {
                let target = try await performBrowserRead { client in
                    let path = try client.canonical(file.path)
                    guard let attrs = try client.attributes(path), attrs.isRegular else {
                        throw TextDocumentReadError.nonRegularFile
                    }
                    return BrowserFile(name: (path as NSString).lastPathComponent, path: path,
                                       isDirectory: false, isSymlink: false, size: attrs.size, modified: attrs.modified)
                }
                guard !disconnected else { return }
                openEditor(target, readOnly: true)
            } catch { if !disconnected { showTemporaryNotice(error.localizedDescription) } }
        }
    }

    func openEditor(_ file: BrowserFile, readOnly: Bool) {
        if localOnly { openLocalEditor(file, readOnly: readOnly); return }
        guard !file.isDirectory, !file.isSymlink, !removing else { return }
        let key = EditorKey(path: file.path, readOnly: readOnly)
        if let existing = editors[key] { existing.activate(); return }
        let present: (RemoteTextSnapshot) -> Void = { [weak self] snapshot in
            guard let self, !self.disconnected else { return }
            if let existing = self.editors[key] { existing.activate(); return }
            let controller = RemoteTextEditor(path: file.path, endpoint: self.endpoint, snapshot: snapshot, readOnly: readOnly, tabGroupID: self.id, reload: { [weak self] in
                guard let self, !self.disconnected else { throw MutyError("SSH connection ended.") }
                if readOnly { return try await self.performBrowserRead { try $0.readDocument(file.path) } }
                guard !self.busy else { throw MutyError("Another SFTP operation is running.") }
                self.busy = true
                defer { self.busy = false; self.refreshAfterRemovalIfNeeded() }
                return try await self.client.perform { try $0.readDocument(file.path) }
            }) { [weak self] bytes, expected in
                guard let self, !self.disconnected else { throw MutyError("SSH connection ended.") }
                guard !self.busy else { throw MutyError("Another SFTP operation is running. Try saving again when it finishes.") }
                self.busy = true; self.status = "Saving file…"
                defer { self.busy = false; self.refreshAfterRemovalIfNeeded() }
                let directory = self.remotePath
                let result = try await self.client.perform { client in
                    let snapshot = try client.saveDocument(file.path, bytes: bytes, expected: expected)
                    return (snapshot, try? client.directoryListing(directory))
                }
                if let entries = result.1 { self.applyRemoteListing(entries) }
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
                    present(try await performBrowserRead { try $0.readDocument(file.path) })
                } catch {
                    if !disconnected { showTemporaryNotice(error.localizedDescription) }
                }
            }
        } else {
            run("Opening file…", work: { try $0.readDocument(file.path) }, success: present)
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
        busy = true; error = nil; progress = nil
        func warn(_ failure: Error) {
            let warning = success + ", but could not refresh the directory: " + failure.localizedDescription
            if let reportWarning { reportWarning(warning) } else { error = warning }
        }
        var changed = false
        defer {
            busy = false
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
                    return Result { try Self.readLocalDirectory(parent) }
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
            throw BrowserFileOperations.itemNameError(error, name: name)
        }
    }

    func removeSelection(remote: Bool, permanently: Bool = false) {
        guard !permanently || (localOnly && !disconnected) else { return }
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
            run("Deleting…", refreshAfter: true) { client in
                try BrowserFileOperations.deletePermanently(files, client: client)
            }
        } else if permanent {
            guard !busy, !removing, !disconnected else { return }
            do { try requireClosedEditors(for: files.map(\.path), remote: true, action: "deleting") }
            catch { self.error = error.localizedDescription; return }
            let useServerRemoval = hasRemoteFolders && client.driver != nil
            let directory = right.directory
            let elevateRemoval = sudoEnabled
            let removalPassword = elevateRemoval ? sudoPasswordInMemory : nil
            let channel = client.independentChannel()
            removalClient = channel
            removing = true
            error = nil
            removalError = nil
            removalJob = Task { [weak self] in
                guard let self else { return }
                let progress = SFTPProgressSink { [weak self, weak channel] value in
                    guard let self, let channel, self.removalClient === channel else { return }
                    self.removalPath = value.name
                }
                defer {
                    channel.shutdown()
                    removalClient = nil
                    removalJob = nil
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
