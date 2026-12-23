import SwiftUI
import Observation
import AppKit
import Network

struct ProfileDraft: Identifiable {
    let id = UUID()
    var profile: SessionProfile
    let original: SessionProfile?
    let fromTemporaryTab: Bool
    init(_ profile: SessionProfile, fromTemporaryTab: Bool = false) {
        self.profile = profile
        original = profile
        self.fromTemporaryTab = fromTemporaryTab
    }
    init(new profile: SessionProfile = SessionProfile(), fromTemporaryTab: Bool = false) {
        self.profile = profile
        original = nil
        self.fromTemporaryTab = fromTemporaryTab
    }
}

@MainActor
@Observable
final class AppModel {
    var profiles: [SessionProfile] = []
    @ObservationIgnored private var transferQueues: [String: SFTPTransferQueue] = [:]
    private final class QueueStoreReference {
        weak var value: SFTPTransferQueueStore?
        init(_ value: SFTPTransferQueueStore) { self.value = value }
    }
    @ObservationIgnored private var transferQueueStores: [String: QueueStoreReference] = [:]
    func transferQueue(for id: UUID, profileID: UUID?, endpoint: String, jump: SessionProfile?) -> SFTPTransferQueue {
        let route = jump.map { $0.id.uuidString + ":" + $0.endpoint } ?? ""
        let key = id.uuidString + ":" + endpoint + "\0" + route
        if let queue = transferQueues[key] { return queue }
        let scope = (profileID?.uuidString ?? "Quick Connect") + "\0" + endpoint + "\0" + route
        let persistence: SFTPTransferQueueStore?
        if readOnly {
            persistence = nil
        } else {
            let disk = transferQueueStores[scope]?.value ?? SFTPTransferQueueStore(directory: store.directory, scope: scope)
            transferQueueStores[scope] = QueueStoreReference(disk)
            persistence = disk
        }
        let queue = persistence?.makeQueue() ?? SFTPTransferQueue()
        transferQueues[key] = queue
        return queue
    }
    private func releaseUnusedTransferQueues() {
        let activeIDs = Set(tabs.map { $0.transferQueueID.uuidString })
        transferQueues = transferQueues.filter { key, _ in
            activeIDs.contains(String(key.prefix(36)))
        }
        transferQueueStores = transferQueueStores.filter { $0.value.value != nil }
    }

    var sessionClipboard: SessionClipboard?
    var selectedProfile: UUID?
    var selectedFolder: String? = nil
    private var emptyFolders: [String] = []
    private var folderColors: [String: String] = [:]
    nonisolated static let manualOrderKey = "sessionManagerManualOrder"
    private var manualOrder: [String: [String]] = [:]
    private var folderIcons: [String: String] = [:]
    var tabs: [SSHConnection] = []
    var selectedTab: UUID? {
        didSet {
            guard let oldValue, oldValue != selectedTab else { return }
            tabs.first { $0.id == oldValue }?.terminal.selectNone()
        }
    }
    let keyLibrary: SSHKeyLibrary
    var backupProgress: String?
    var fullBackupExport = false
    var lockedBackup: LockedBackup?
    var configurationImport: ConfigurationBackup?
    var importPreview: SessionImportPreview?
    var mobaXtermImport: MobaXtermImport?
    var splitMode = "none"
    struct TabGroup {
        var tabs: [UUID] = []
        var selected: UUID?

        mutating func remove(_ id: UUID) {
            guard let index = tabs.firstIndex(of: id) else { return }
            tabs.remove(at: index)
            if selected == id { selected = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)] }
        }
    }

    private(set) var splitGroups: [TabGroup] = []
    var splitSlots: [UUID?] { splitGroups.map(\.selected) }
    var splitColumnFraction: CGFloat = 0.5
    var splitRowFraction: CGFloat = 0.5
    private(set) var activeSplitIndex = 0

    private static func paneCount(for mode: String) -> Int? {
        switch mode {
        case "right", "bottom": return 2
        default: return nil
        }
    }

    func split(_ mode: String, secondary: UUID? = nil) {
        defer { clearVisibleOutputIndicators() }
        guard let count = Self.paneCount(for: mode), !tabs.isEmpty else { resetSplit(); return }
        var groups = splitGroups
        if groups.isEmpty {
            let ids = tabs.map(\.id)
            let current = selectedTab ?? ids.first
            groups = [.init(tabs: ids, selected: current)]
        }
        while groups.count < count { groups.append(.init()) }
        if let secondary, let source = groups.firstIndex(where: { $0.tabs.contains(secondary) }), source != 1 {
            groups[source].remove(secondary)
            groups[1].tabs.append(secondary)
            groups[1].selected = secondary
        } else if let secondary, groups[1].tabs.contains(secondary) {
            groups[1].selected = secondary
        }
        splitMode = mode
        splitGroups = groups
        activeSplitIndex = groups.firstIndex(where: { $0.selected == selectedTab && selectedTab != nil })
            ?? groups.firstIndex(where: { $0.selected != nil }) ?? 0
        selectedTab = groups[activeSplitIndex].selected
    }

    private func resetSplit() {
        if !splitGroups.isEmpty {
            let order = splitGroups.flatMap(\.tabs)
            let connections = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
            tabs = order.compactMap { connections[$0] } + tabs.filter { !order.contains($0.id) }
        }
        splitMode = "none"
        splitGroups = []
        activeSplitIndex = 0
        if selectedTab == nil { selectedTab = tabs.first?.id }
    }

    @discardableResult
    func moveTab(_ id: UUID, to group: Int, before target: UUID? = nil) -> Bool {
        guard splitGroups.indices.contains(group), tabs.contains(where: { $0.id == id }),
              id != target else { return false }
        if let source = splitGroups.firstIndex(where: { $0.tabs.contains(id) }) {
            splitGroups[source].remove(id)
        }
        let index = target.flatMap { splitGroups[group].tabs.firstIndex(of: $0) } ?? splitGroups[group].tabs.count
        splitGroups[group].tabs.insert(id, at: index)
        splitGroups[group].selected = id
        activeSplitIndex = group
        selectedTab = id
        clearVisibleOutputIndicators()
        return true
    }

    func focusGroup(_ index: Int) {
        guard splitGroups.indices.contains(index), activeSplitIndex != index else { return }
        activeSplitIndex = index
        selectedTab = splitGroups[index].selected
    }

    func selectTab(_ id: UUID) {
        guard selectedTab != id, tabs.contains(where: { $0.id == id }) else { return }
        if !splitGroups.isEmpty {
            if let group = splitGroups.firstIndex(where: { $0.tabs.contains(id) }) {
                activeSplitIndex = group
            } else {
                splitGroups[activeSplitIndex].tabs.append(id)
            }
            splitGroups[activeSplitIndex].selected = id
        }
        selectedTab = id
        clearVisibleOutputIndicators()
    }

    func cycleTab(_ direction: Int) {
        let candidates = splitMode == "none" ? tabs.map(\.id) : splitGroups.flatMap(\.tabs)
        guard !candidates.isEmpty else { return }
        guard let current = candidates.firstIndex(where: { $0 == selectedTab }) else {
            if let target = direction < 0 ? candidates.last : candidates.first { selectTab(target) }
            return
        }
        selectTab(candidates[(current + direction + candidates.count) % candidates.count])
    }

    func requestFind() {
        if let connection = selectedConnection, connection.showingSFTP, let browser = connection.fileBrowser {
            browser.focusFilter()
        } else {
            terminalFindRequest = UUID()
        }
    }

    @ObservationIgnored weak var savedSessionSearchField: NSSearchField?
    var terminalFindRequest = UUID()
    var quickConnect = false
    static let localShellButtonBarKey = "localShellButtonBarSet"
    func requestQuickConnect() {
        guard !quickConnect else { return }
        quickConnect = true
    }

    func validateSSHKeySelection(_ profile: SessionProfile) throws {
        if let keyID = profile.keyID {
            _ = try keyLibrary.path(for: keyID)
        } else {
            guard let path = profile.identityFile, !path.isEmpty else { throw MutyError("Choose an SSH identity file.") }
            try SSHKeyLibrary.validateConnectionKey(URL(fileURLWithPath: NSString(string: path).expandingTildeInPath))
        }
    }

    func usePasswordForSessions(usingKey id: UUID) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        var updated = profiles
        for index in updated.indices where updated[index].authentication.supportsKey && updated[index].keyID == id {
            updated[index].authentication = .password
            updated[index].keyID = nil
            updated[index].identityFile = nil
        }
        try saveCatalog(updated, folders: emptyFolders)
        profiles = updated
    }
    var newFolderPrompt = false
    var bulkEditing: BulkEditRequest?
    var editing: ProfileDraft?
    var editingTab: UUID?
    var editingTabConnection: SSHConnection? { editingTab.flatMap { id in tabs.first { $0.id == id } } }
    @ObservationIgnored var confirmSessionSettingsChange: ((String, String) -> Bool)?
    func confirmSessionSettings(_ title: String, text: String) -> Bool {
        confirmSessionSettingsChange?(title, text) ?? confirm(title, text: text)
    }
    private(set) var operationNotice: OperationNotice? { didSet { scheduleStatusDismissal() } }
    var operationStatus: String? {
        get { operationNotice?.message }
        set { operationNotice = newValue.map { OperationNotice(message: $0, kind: .success) } }
    }
    func showOperationStatus(_ message: String, kind: OperationNotice.Kind) {
        operationNotice = OperationNotice(message: message, kind: kind)
    }
    @ObservationIgnored private var statusDismissal: Task<Void, Never>?
    var errorMessage: String?
    @ObservationIgnored private var shutdownErrors: [String]?
    private(set) var readOnly = false
    private let store: ProfileStore
    let vault: VaultStore
    private let passwordStore: any CredentialStore
    @ObservationIgnored private var startupHandled = false
    var startupSessionIDs: [UUID] = {
        let defaults = UserDefaults.standard
        let values = defaults.stringArray(forKey: "startupSessionIDs")
            ?? defaults.string(forKey: "startupSessionID").map { [$0] } ?? []
        var seen = Set<UUID>()
        return values.compactMap(UUID.init(uuidString:)).filter { seen.insert($0).inserted }
    }() {
        didSet {
            UserDefaults.standard.set(startupSessionIDs.map(\.uuidString), forKey: "startupSessionIDs")
            if startupSessionIDs.isEmpty, !oldValue.isEmpty,
               selectedStartupAction == nil || selectedStartupAction == "session" {
                selectedStartupAction = "empty"
            }
        }
    }
    private var selectedStartupAction = UserDefaults.standard.string(forKey: "startupAction") {
        didSet { UserDefaults.standard.set(selectedStartupAction, forKey: "startupAction") }
    }
    private var fallbackStartupAction: String {
        UserDefaults.standard.string(forKey: "startupEmptyAction") ?? "empty"
    }
    var startupAction: String {
        get {
            if selectedStartupAction == "session", startupSessionIDs.isEmpty { return "empty" }
            return selectedStartupAction ?? (startupSessionIDs.isEmpty ? fallbackStartupAction : "session")
        }
        set { selectedStartupAction = newValue }
    }
    var configurationFolders: [String] { emptyFolders }
    func folderColor(_ path: String?) -> String? {
        var current = path
        while let value = current {
            if let color = folderColors[value] { return color }
            current = value.split(separator: "/").dropLast().joined(separator: "/")
            if current?.isEmpty == true { current = nil }
        }
        return nil
    }

    func setFolderColor(_ color: String?, for path: String) {
        guard !readOnly, folders.contains(path) else { return }
        var updated = folderColors
        if let color { updated[path] = color } else { updated.removeValue(forKey: path) }
        do {
            try saveCatalog(profiles, folders: folders, folderColors: updated)
            folderColors = updated
        } catch { errorMessage = error.localizedDescription }
    }

    func folderIcon(_ path: String?) -> String? {
        guard let path else { return nil }
        return folderIcons[path]
    }

    func setFolderIcon(_ icon: String?, for path: String) {
        guard !readOnly, folders.contains(path) else { return }
        var updated = folderIcons
        if let icon { updated[path] = icon } else { updated.removeValue(forKey: path) }
        do {
            try saveCatalog(profiles, folders: folders, folderIcons: updated)
            folderIcons = updated
        } catch { errorMessage = error.localizedDescription }
    }
    var selectedConnection: SSHConnection? { tabs.first { $0.id == selectedTab } }
    func tabTitle(_ connection: SSHConnection) -> String {
        let base = connection.tabName ?? connection.profile.name
        let siblings = tabs.filter { ($0.tabName ?? $0.profile.name) == base }
        guard let index = siblings.firstIndex(where: { $0.id == connection.id }), index > 0 else { return base }
        return "\(base) (\(index))"
    }

    func currentFolder(for connection: SSHConnection) -> String? {
        if !connection.temporary, let profile = profiles.first(where: { $0.id == connection.profile.id }) {
            return profile.folder
        }
        return connection.profile.folder
    }

    private func scheduleStatusDismissal() {
        statusDismissal?.cancel()
        guard let notice = operationNotice, notice.kind != .progress else { statusDismissal = nil; return }
        statusDismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.operationStatus = nil
        }
    }


    @ObservationIgnored private var interruptedTabs = Set<UUID>()
    @ObservationIgnored private var reconnectMonitor: NWPathMonitor?

    private func cancelPendingReconnect(_ id: UUID) {
        interruptedTabs.remove(id)
        if interruptedTabs.isEmpty {
            reconnectMonitor?.cancel()
            reconnectMonitor = nil
        }
    }

    private func transportFailed(_ id: UUID) {
        guard shutdownErrors == nil, UserDefaults.standard.bool(forKey: "autoReconnect") else { return }
        interruptedTabs.insert(id)
        guard reconnectMonitor == nil else { return }
        let monitor = NWPathMonitor()
        reconnectMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard path.status == .satisfied else { return }
            MainActor.assumeIsolated {
                guard let self, let monitor, self.reconnectMonitor === monitor else { return }
                monitor.cancel()
                self.reconnectMonitor = nil
                let pending = self.interruptedTabs
                self.interruptedTabs.removeAll()
                guard self.shutdownErrors == nil, UserDefaults.standard.bool(forKey: "autoReconnect") else { return }
                for tab in self.tabs where pending.contains(tab.id) && !tab.running {
                    self.reconnect(tab, automatic: true)
                }
            }
        }
        monitor.start(queue: .main)
    }

    init(store: ProfileStore = ProfileStore(), keychain: (any CredentialStore)? = nil) {
        self.store = store
        let vault = VaultStore(directory: store.directory)
        keyLibrary = SSHKeyLibrary(directory: store.directory.appendingPathComponent("SSHKeys", isDirectory: true), vault: vault)
        self.vault = vault; self.passwordStore = keychain ?? vault
        do {
            let catalog = try store.loadCatalog()
            profiles = catalog.profiles
            emptyFolders = catalog.folders
            folderColors = catalog.folderColors
            folderIcons = catalog.folderIcons
            manualOrder = catalog.manualOrder
        }
        catch { readOnly = true; errorMessage = error.localizedDescription }
        if vault.needsSetup && passwordStore is VaultStore {
            for index in profiles.indices { profiles[index].savePassword = false }
        }
    }

    private func saveCatalog(_ profiles: [SessionProfile], folders: [String], folderColors: [String: String]? = nil,
                             folderIcons: [String: String]? = nil, order: [String: [String]]? = nil) throws {
        var savedOrder = order ?? manualOrder
        if !savedOrder.isEmpty {
            // Remove deleted and relocated rows so a recreated folder starts fresh.
            var members = [String: Set<String>]()
            for path in Self.folderPaths(profiles, folders) {
                let parent = path.split(separator: "/").dropLast().joined(separator: "/")
                members[parent, default: []].insert(TreeItem.folder(path).id)
            }
            for profile in profiles {
                members[normalizedFolder(profile.folder) ?? "", default: []].insert(TreeItem.session(profile).id)
            }
            for (parent, keys) in savedOrder {
                let valid = keys.filter { members[parent]?.contains($0) == true }
                savedOrder[parent] = valid.isEmpty ? nil : valid
            }
        }
        try store.save(ProfileCatalog(profiles: profiles, folders: folders,
                                      folderColors: folderColors ?? self.folderColors,
                                      folderIcons: folderIcons ?? self.folderIcons, manualOrder: savedOrder))
        if manualOrder != savedOrder { manualOrder = savedOrder }
    }

    func openStartupSession() {
        guard !startupHandled else { return }
        startupHandled = true
        guard !readOnly else { return }
        let action = startupAction
        if action == "session" {
            let startupProfiles = startupSessionIDs.compactMap { id in profiles.first { $0.id == id } }
            if !startupProfiles.isEmpty {
                for profile in startupProfiles { connect(profile) }
                return
            }
        }
        switch action {
        case "localShell": openLocalShell()
        case "quickConnect": quickConnect = true
        default: break
        }
    }

    func sessionsForBulkEdit(_ rows: Set<SessionRowID>) -> [SessionProfile] {
        let ids = Set(rows.compactMap(\.profileID))
        let folders = rows.filter { $0.location == .folder }
        return profiles.filter { profile in
            return ids.contains(profile.id) || folders.contains { row in
                guard let folder = row.folderPath else { return true }
                return profile.folder == folder || profile.folder?.hasPrefix(folder + "/") == true
            }
        }
    }

    func editSelectedSessions(_ rows: Set<SessionRowID>) {
        let affected = sessionsForBulkEdit(rows)
        guard !readOnly, !affected.isEmpty else { return }
        bulkEditing = BulkEditRequest(folder: "Selected items", profiles: affected,
            includesSubfolders: rows.contains { $0.location == .folder })
    }

    func editFolderSessions(_ folder: String?) {
        let affected = profiles.filter { profile in
            guard let folder else { return true }
            return profile.folder == folder || profile.folder?.hasPrefix(folder + "/") == true
        }
        bulkEditing = BulkEditRequest(folder: folder, profiles: affected)
    }

    func applyBulkEdit(_ request: BulkEditRequest, user: String?, keyID: UUID?,
                       changeJump: Bool, jumpID: UUID?, credentialID: UUID? = nil,
                       sshEnabled: Bool? = nil, sftpEnabled: Bool? = nil,
                       changeColor: Bool = false, color: String? = nil,
                       changeTheme: Bool = false, terminalTheme: String? = nil,
                       changeButtonBar: Bool = false, buttonBarSet: String? = nil,
                       changeIcon: Bool = false, icon: String? = nil) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        guard !request.profiles.isEmpty else { throw MutyError("No sessions in this folder.") }
        guard request.profiles.allSatisfy({ original in profiles.contains(original) }) else {
            throw MutyError("Sessions changed. Close and reopen Bulk Edit.")
        }
        guard credentialID == nil || (user == nil && keyID == nil) else { throw MutyError("Assign a shared credential separately from username or SSH key changes.") }
        if changeIcon, let icon, SessionIcon(rawValue: icon) == nil { throw MutyError("Invalid session icon.") }
        let shared: SavedCredential?
        if let credentialID { try vault.ensureAvailable(); shared = try vault.credential(credentialID) } else { shared = nil }
        if let keyID { _ = try keyLibrary.path(for: keyID) }
        if changeButtonBar, let selection = buttonBarSet, !selection.isEmpty {
            guard let id = UUID(uuidString: selection),
                  SendStringButtonStore.shared.document.sets.contains(where: { $0.id == id }) else {
                throw MutyError("Button Bar set is missing. Select another set.")
            }
        }
        let ids = Set(request.profiles.map(\.id))
        var updated = profiles
        var authenticationIDs = Set<UUID>()
        for index in updated.indices where ids.contains(updated[index].id) {
            if updated[index].connectionType.usesSSH {
                if let sshEnabled { updated[index].sshEnabled = sshEnabled }
                if let sftpEnabled { updated[index].sftpEnabled = sftpEnabled }
                if user != nil { updated[index].credentialID = nil }
                if let shared {
                    updated[index].credentialID = shared.id; updated[index].user = shared.username
                    updated[index].authentication = .password; updated[index].savePassword = false
                    updated[index].keyID = nil; updated[index].identityFile = nil
                }
                if let user {
                    updated[index].user = user.trimmingCharacters(in: .whitespacesAndNewlines)
                    if updated[index].user != profiles[index].user { updated[index].savePassword = false }
                }
                if let keyID {
                    updated[index].keyID = keyID; updated[index].identityFile = nil
                    if updated[index].authentication != .keyAndPassword {
                        updated[index].authentication = .identityFile
                        updated[index].credentialID = nil
                        updated[index].savePassword = false
                    }
                }
                if changeJump { updated[index].jumpHostID = jumpID }
                let original = profiles[index]
                let changed = updated[index]
                if changed.user != original.user || changed.keyID != original.keyID ||
                    changed.identityFile != original.identityFile || changed.credentialID != original.credentialID ||
                    changed.authentication != original.authentication || changed.savePassword != original.savePassword ||
                    changed.jumpHostID != original.jumpHostID || changed.sshEnabled != original.sshEnabled ||
                    changed.sftpEnabled != original.sftpEnabled {
                    authenticationIDs.insert(original.id)
                }
            }
            if changeIcon { updated[index].icon = icon }
            if changeColor { updated[index].color = color }
            if changeTheme { updated[index].terminalTheme = terminalTheme }
            if changeButtonBar { updated[index].buttonBarSet = buttonBarSet }
            updated[index] = try updated[index].validated()
        }
        // Validate the final graph, including sessions outside the edited folder.
        for profile in updated {
            if let id = profile.jumpHostID {
                guard let jump = updated.first(where: { $0.id == id }), jump.id != profile.id,
                      jump.connectionType == .ssh, jump.jumpHostID == nil else {
                    throw MutyError("Invalid jump host for " + profile.name + ". Self-reference and nested jump hosts are not supported.")
                }
            }
        }
        try saveCatalog(updated, folders: emptyFolders)
        tabs.filter { authenticationIDs.contains($0.profile.id) || $0.profile.jumpHostID.map(authenticationIDs.contains) == true }
            .forEach { $0.revokeAuthentication() }
        profiles = updated
        if changeButtonBar {
            for tab in tabs where !tab.temporary && ids.contains(tab.profile.id) {
                tab.buttonBarSelection = nil
            }
        }
    }

    @discardableResult
    func saveButtonBarSelection(_ value: String?, for connection: SSHConnection) -> Bool {
        if connection.temporary {
            connection.profile.buttonBarSet = value
        }
        if connection.temporary, connection.profile.connectionType == .localShell {
            UserDefaults.standard.set(value ?? "", forKey: Self.localShellButtonBarKey)
            return true
        }
        guard !connection.temporary, let index = profiles.firstIndex(where: { $0.id == connection.profile.id }) else { return true }
        var updated = profiles
        updated[index].buttonBarSet = value
        guard persist(updated) else { return false }
        connection.profile.buttonBarSet = value
        return true
    }

    func removeButtonBarSet(_ id: UUID) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        let buttons = SendStringButtonStore.shared
        let checkpoint = buttons.checkpoint()
        let value = id.uuidString
        let affectedProfiles = Set(profiles.filter { $0.buttonBarSet == value }.map(\.id))
        var updated = profiles
        for index in updated.indices where updated[index].buttonBarSet == value {
            updated[index].buttonBarSet = ""
        }
        try buttons.removeSet(id)
        do {
            if !affectedProfiles.isEmpty { try saveCatalog(updated, folders: emptyFolders) }
        } catch {
            buttons.rollback(checkpoint)
            throw error
        }
        profiles = updated
        for tab in tabs {
            let profileMatched = tab.profile.buttonBarSet == value || (!tab.temporary && affectedProfiles.contains(tab.profile.id))
            if tab.profile.buttonBarSet == value { tab.profile.buttonBarSet = "" }
            if tab.buttonBarSelection == .named(id) || (tab.buttonBarSelection == nil && profileMatched) {
                tab.buttonBarSelection = .defaultSet
            }
        }
        if UserDefaults.standard.string(forKey: Self.localShellButtonBarKey) == value {
            UserDefaults.standard.set("", forKey: Self.localShellButtonBarKey)
        }
    }

    func renameTab(_ tab: SSHConnection, to name: String?) {
        tab.tabName = name
    }

    func makeFullBackup(includePasswords: Bool = true, includeKeys: Bool = false, progress: ((String) -> Void)? = nil) async throws -> FullBackup {
        progress?("Reading sessions and folders…")
        await Task.yield()
        let bookmarks = SFTPBookmarks.shared
        if let error = bookmarks.loadError { throw MutyError(error) }
        if includePasswords { try preparePasswordStorage() }
        let snapshot = profiles
        defer { backupProgress = nil }
        var configuration = try ConfigurationBackup(sessions: snapshot.map { profile in
            let profile = includePasswords ? try effectiveProfile(profile) : profile
            let key = keyLibrary.keys.first { $0.id == profile.keyID }
            return PortableSession(profile, keyName: key?.name, keyFingerprint: key?.fingerprint, includeCredentialLink: includePasswords)
        }, folders: configurationFolders, folderColors: folderColors, folderIcons: folderIcons,
            buttonBar: try SendStringButtonStore.shared.snapshot())
        configuration.treeLayout = .init(manual: UserDefaults.standard.bool(forKey: Self.manualOrderKey),
                                         order: manualOrder)
        let settings = BackupSettings(model: self)
        let store = OutputHighlightStore.shared
        let highlights = BackupHighlights(enabled: store.enabled, rules: store.rules)
        progress?("Exporting global settings and \(highlights.rules.count) highlighting rules.")
        let keys = includeKeys ? try keyLibrary.backupKeys(profiles: snapshot, configuration: &configuration, includePasswords: includePasswords) : nil
        if let keys { progress?("Exporting \(keys.count) SSH private keys.") }
        progress?("Exporting \(bookmarks.byDestination.values.reduce(0) { $0 + $1.count }) bookmarks.")
        var passwords: [BackupPassword] = []
        let saved = snapshot.filter { $0.connectionType.usesSSH && $0.authentication.supportsPassword && $0.credentialID == nil && $0.savePassword }
        for profile in saved where includePasswords {
            try Task.checkCancellation()
            guard let secret = try passwordStore.read(id: profile.id) else { throw MutyError("Saved password is missing for " + profile.name) }
            passwords.append(BackupPassword(sessionID: profile.id, password: secret))
        }
        try Task.checkCancellation()
        let credentials = includePasswords ? try vault.snapshot().credentials : []
        for profile in snapshot { progress?("Exporting session: " + profile.name) }
        progress?("Exporting \(configuration.folders.count) folders and Button Bar.")
        progress?("Exporting \(passwords.count) saved passwords.")
        for credential in credentials { progress?("Exporting shared credential: " + credential.title) }
        return FullBackup(configuration: configuration, passwords: passwords, credentials: includePasswords ? credentials : nil,
                          privateKeys: keys, bookmarks: bookmarks.byDestination, settings: settings, highlights: highlights)
    }

    struct ConfigurationRestorePlan {
        let summary: String
        let requiresCredentialApproval: Bool
        fileprivate let settings: BackupSettings?
        fileprivate let highlights: BackupHighlights?
        fileprivate let restoredManualMode: Bool?
        fileprivate let source: ProfileCatalog
        fileprivate let catalog: ProfileCatalog
        fileprivate let keys: [SSHKeyRecord]
        fileprivate let externalBindings: Set<UUID>
        fileprivate let additions: [BackupKey]
        fileprivate let records: [SSHKeyRecord]
        fileprivate let bookmarks: SFTPBookmarks.Restore?
        fileprivate let vaultSource: VaultDocument?
        fileprivate let vaultChange: VaultChange?
        fileprivate let buttonBarChange: ButtonBarChange?
        fileprivate let messages: [String]
        fileprivate let result: String
        fileprivate let passwordSummary: String

        fileprivate struct VaultChange {
            let before: VaultDocument
            let after: VaultDocument
        }

        fileprivate struct ButtonBarChange {
            let before: SendStringButtonStore.Checkpoint
            let after: ButtonBarDocument
            let localSet: UUID?
        }
    }

    private var restoreCatalog: ProfileCatalog {
        ProfileCatalog(profiles: profiles, folders: emptyFolders, folderColors: folderColors, folderIcons: folderIcons, manualOrder: manualOrder)
    }

    private var restoreKeyIDs: Set<UUID> {
        Set(keyLibrary.keys.filter { $0.pendingDeletion != true }.map(\.id))
    }

    func prepareRestore(_ backup: ConfigurationBackup, selected requested: Set<UUID>, keyBindings: [UUID: UUID],
                        options: RestoreOptions = .init()) throws -> ConfigurationRestorePlan {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        _ = try backup.validated()
        var credentialResults: [String] = []
        var prepared = backup
        // Independent categories may refer to matching local profiles, but must never create sessions.
        let selected: Set<UUID>
        if options.restoreSessions {
            selected = requested
        } else {
            selected = ConfigurationImportPlan(backup: backup, existing: profiles, selected: Set(backup.sessions.map(\.id)),
                                               keyBindings: [:], availableKeys: []).existingIDs
        }
        let selectedSessions = backup.sessions.filter { selected.contains($0.id) }
        let referenced = Set(selectedSessions.compactMap(\.credentialID))
        let restoreAll = options.restoreSessions && backup.sessions.allSatisfy { selected.contains($0.id) }
        let includeUnlinked = restoreAll || !options.restoreSessions
        let incomingCredentials = backup.restoredCredentials.filter { includeUnlinked || referenced.contains($0.id) }
        let selectedKeyIDs = Set(selectedSessions.compactMap { entry in
            entry.connectionType.usesSSH && entry.authentication.supportsKey ? keyBindings[entry.id] : nil
        })
        let additions = options.restoreKeys ? backup.newKeys(in: keyLibrary.keys).filter { key in
            includeUnlinked || selectedKeyIDs.contains(key.id)
        } : []
        var records = additions.map(\.record)
        let hasSecrets = options.restorePasswords && (additions.contains { $0.passphrase != nil } || !incomingCredentials.isEmpty ||
            selectedSessions.contains { backup.restoredPasswords[$0.id] != nil })
        var before: VaultDocument?
        var candidate: VaultDocument?
        var mapping: [UUID: UUID] = [:]
        var changedSharedPasswords = Set<UUID>()
        var processedShared = 0
        var addedPasswords = 0
        var replacedPasswords = 0
        var keptPasswords = 0
        if hasSecrets {
            try vault.ensureAvailable()
            before = try vault.snapshot(); candidate = before
            for index in additions.indices {
                guard let secret = additions[index].passphrase else { continue }
                let id = UUID()
                records[index].passphraseID = id
                candidate!.sessionPasswords[id.uuidString] = secret
            }
            let existingCredentials = before!.credentials
            var matchedCredentialIDs = Set<UUID>()
            for incoming in incomingCredentials {
                processedShared += 1
                _ = try incoming.validated()
                let idMatch = existingCredentials.first { $0.id == incoming.id }
                let nameMatch = existingCredentials.first { $0.title.caseInsensitiveCompare(incoming.title) == .orderedSame }
                if let idMatch, let nameMatch, idMatch.id != nameMatch.id {
                    throw MutyError("Shared credential conflict: " + incoming.title + ". UUID and name match different credentials; resolve the name conflict first.")
                }
                if let existing = idMatch ?? nameMatch {
                    guard matchedCredentialIDs.insert(existing.id).inserted else {
                        throw MutyError("Shared credential conflict: " + incoming.title + ". Multiple backup credentials match the same existing credential.")
                    }
                    guard existing.username == incoming.username else { throw MutyError("Shared credential conflict: " + incoming.title + ". Username differs; rename or remove the existing credential first.") }
                    mapping[incoming.id] = existing.id
                    if options.replacePasswords { replacedPasswords += 1 } else { keptPasswords += 1 }
                    if options.replacePasswords, let index = candidate!.credentials.firstIndex(where: { $0.id == existing.id }) {
                        if !existing.password.utf8.elementsEqual(incoming.password.utf8) {
                            changedSharedPasswords.insert(existing.id)
                        }
                        var value = incoming; value.id = existing.id; candidate!.credentials[index] = value
                    }
                    credentialResults.append(options.replacePasswords ? "Updated shared credential: " + incoming.title : "Kept shared credential: " + incoming.title)
                } else {
                    addedPasswords += 1
                    candidate!.credentials.append(incoming); mapping[incoming.id] = incoming.id
                    credentialResults.append("Added shared credential: " + incoming.title)
                }
            }
        }
        for index in prepared.sessions.indices {
            if let id = prepared.sessions[index].credentialID {
                if options.restorePasswords && selected.contains(prepared.sessions[index].id) {
                    guard let mapped = mapping[id] else { throw MutyError("Shared credential is missing from backup.") }
                    prepared.sessions[index].credentialID = mapped
                } else { prepared.sessions[index].credentialID = nil }
            }
        }
        let keys = restoreKeyIDs.union(records.map(\.id))
        let plan = ConfigurationImportPlan(backup: prepared, existing: profiles, selected: selected, keyBindings: keyBindings, availableKeys: keys)
        guard selected.count == plan.profiles.count + plan.existingIDs.count else {
            throw MutyError("Resolve the highlighted conflicts and missing keys, or exclude those sessions before importing.")
        }
        let externalBindings = Set(plan.profiles.compactMap(\.keyID))
            .intersection(keyLibrary.keys.filter { !$0.imported }.map(\.id))
        for id in externalBindings { try keyLibrary.verifyExternalBinding(id) }
        var credentialLinks: [String] = []
        var updated = profiles + plan.profiles
        var restored = 0
        if hasSecrets {
            for entry in prepared.sessions where selected.contains(entry.id) {
                if let linked = entry.credentialID {
                    if let match = updated.firstIndex(where: { $0.id == entry.id }) ?? updated.firstIndex(where: { $0.name == entry.name && $0.folder == SessionProfile.canonicalFolder(entry.folder) }) {
                        let isNew = !profiles.contains(where: { $0.id == updated[match].id })
                        let ownPassword = candidate!.sessionPasswords[updated[match].id.uuidString]
                        if isNew || (options.linkExistingCredentials && updated[match].authentication.supportsPassword &&
                                     (options.replacePasswords || (updated[match].credentialID == nil && ownPassword == nil))) {
                            let destination = updated[match]
                            if !options.replacePasswords, let local = before?.credentials.first(where: { $0.id == linked }),
                               !profiles.contains(where: {
                                   $0.credentialID == linked && $0.host.utf8.elementsEqual(destination.host.utf8) &&
                                   $0.port == destination.port && $0.jumpHostID == destination.jumpHostID
                               }) {
                                credentialLinks.append("\(local.title) → \(local.username)@\(destination.host):\(destination.port)")
                            }
                            updated[match].credentialID = linked
                            updated[match].savePassword = false
                            candidate!.sessionPasswords.removeValue(forKey: updated[match].id.uuidString)
                        }
                    }
                    continue
                }
                guard let secret = backup.restoredPasswords[entry.id] else { continue }
                try VaultStore.validatePassword(secret)
                guard let index = updated.firstIndex(where: { $0.id == entry.id }) ?? updated.firstIndex(where: { $0.name == entry.name && $0.folder == SessionProfile.canonicalFolder(entry.folder) }),
                      updated[index].connectionType.usesSSH, updated[index].authentication.supportsPassword,
                      (updated[index].credentialID == nil || (options.linkExistingCredentials && options.replacePasswords)), updated[index].host == entry.host,
                      updated[index].user == entry.user, updated[index].port == entry.port else {
                    throw MutyError("Cannot restore password for " + entry.name + ": destination or authentication differs.")
                }
                let destination = updated[index]
                // A disabled vault slot may belong to a previous host or username.
                guard !keyLibrary.keys.contains(where: { $0.passphraseID == destination.id }) else {
                    throw MutyError("Session ID conflicts with an SSH key passphrase.")
                }
                let id = destination.id.uuidString
                if candidate!.sessionPasswords[id] != nil && !options.replacePasswords &&
                    (!destination.savePassword || !profiles.contains(where: { $0.id == destination.id && $0.savePassword && $0.credentialID == nil })) {
                    throw MutyError("Inactive password for " + entry.name + ". Exclude this session or explicitly replace existing passwords.")
                }
                if options.linkExistingCredentials && options.replacePasswords { updated[index].credentialID = nil }
                if candidate!.sessionPasswords[id] == nil || options.replacePasswords {
                    if candidate!.sessionPasswords[id] == nil { addedPasswords += 1 }
                    else { replacedPasswords += 1 }
                    candidate!.sessionPasswords[id] = secret; restored += 1
                } else { keptPasswords += 1 }
                updated[index].savePassword = true
            }
        }
        let passwordSummary = "\(addedPasswords) missing passwords will be restored. \(replacedPasswords) existing passwords will be replaced. \(keptPasswords) existing passwords will be kept. Counts include session passwords and shared credentials."
        let paths = restoreAll ? backup.folders.compactMap(SessionProfile.canonicalFolder) : []
        let folders = paths.isEmpty ? emptyFolders : Array(Set(emptyFolders + paths)).sorted()
        let knownFolders = Set(Self.folderPaths(plan.profiles, paths))
        let existingFolders = Set(self.folders)
        let newFolders = knownFolders.subtracting(existingFolders)
        let validFolderColors = Set(["Red", "Orange", "Yellow", "Green", "Blue", "Purple"])
        var restoredFolderColors = folderColors
        for (path, color) in backup.folderColors where newFolders.contains(path) && validFolderColors.contains(color) {
            restoredFolderColors[path] = color
        }
        var restoredFolderIcons = folderIcons
        for (path, icon) in backup.folderIcons where newFolders.contains(path) && FolderIcon(rawValue: icon) != nil {
            restoredFolderIcons[path] = icon
        }
        let addedFolderCount = newFolders.count
        let incomingButtonBar = options.restoreButtonBar ? backup.buttonBar : nil
        var summaryLines = [
            "Sessions: \(plan.profiles.count) will be added; \(plan.existingIDs.count) existing sessions will be kept.",
            "Folders: \(addedFolderCount) will be added."
        ]
        let settings = options.restoreSettings ? backup.restoredSettings?.mapped(to: plan.sessionMapping) : nil
        let highlights = options.restoreHighlights ? backup.restoredHighlights : nil
        if let settings {
            summaryLines.append("Global settings will be replaced, including startup and paste preferences.")
            if settings.startupAction == "session" {
                summaryLines.append("Saved sessions will open at next launch: \(settings.startupIDs.count).")
            }
        }
        if let highlights {
            try highlights.validate()
            summaryLines.append("Syntax Highlighting will be replaced with \(highlights.rules.count) rules.")
        }
        let restoreLayout = restoreAll && profiles.isEmpty && existingFolders.isEmpty
        let restoredMode = restoreLayout ? backup.treeLayout?.manual : nil
        var restoredOrder = manualOrder
        if options.restoreSessions, let layout = backup.treeLayout, !plan.profiles.isEmpty || !newFolders.isEmpty {
            restoredOrder = mergeTreeOrder(layout.order, source: backup, mapping: plan.sessionMapping, profiles: updated,
                                           folders: folders, restoreAll: restoreLayout)
            if let restoredMode {
                summaryLines.append("Session tree: " + (restoredMode ? "Manual Order" : "Sort by Name") + ". Saved manual order will be restored.")
            } else if restoredOrder != manualOrder {
                summaryLines.append("New items will follow existing items in manual order.")
            }
        }
        let bookmarks = options.restoreBookmarks ? try SFTPBookmarks.shared.prepareMerge(backup.restoredBookmarks, mapping: plan.sessionMapping) : nil
        if let bookmarks { summaryLines.append("Bookmarks: \(bookmarks.count) will be added. Existing bookmarks will be kept.") }
        if !records.isEmpty {
            summaryLines.append("SSH keys: \(records.count) managed copies will be added, including \(records.filter { $0.passphraseID != nil }.count) saved passphrases.")
        }
        if !credentialLinks.isEmpty {
            summaryLines.insert("Allow these servers to use saved local credentials?\n" + credentialLinks.joined(separator: "\n"), at: 0)
        }
        if hasSecrets {
            summaryLines.append("Passwords: \(addedPasswords) will be added; \(replacedPasswords) replaced; \(keptPasswords) kept.")
            summaryLines.append("Password counts include session passwords and shared credentials.")
        }
        if !changedSharedPasswords.isEmpty {
            let selectedExistingIDs = Set(selectedSessions.compactMap { entry -> UUID? in
                guard plan.existingIDs.contains(entry.id) else { return nil }
                let folder = SessionProfile.canonicalFolder(entry.folder)
                return (profiles.first { $0.id == entry.id } ??
                        profiles.first { $0.name == entry.name && $0.folder == folder })?.id
            })
            let outsideSelection = profiles.count { profile in
                guard !selectedExistingIDs.contains(profile.id), let credentialID = profile.credentialID else { return false }
                return changedSharedPasswords.contains(credentialID)
            }
            if outsideSelection == 1 {
                summaryLines.append("Replacing shared passwords also affects 1 session outside your selection.")
            } else if outsideSelection > 1 {
                summaryLines.append("Replacing shared passwords also affects \(outsideSelection) sessions outside your selection.")
            }
        }
        if incomingButtonBar != nil {
            summaryLines.append("Button Bar: current sets, commands and folder assignments will be replaced.")
        }
        let finalButtonBar = incomingButtonBar ?? SendStringButtonStore.shared.document
        let availableButtonBars = Set(finalButtonBar.sets.map(\.id))
        let buttonBarProfiles = incomingButtonBar == nil ? plan.profiles : updated
        let missingButtonBarCount = buttonBarProfiles.filter { profile in
            guard let selection = profile.buttonBarSet, let id = UUID(uuidString: selection) else { return false }
            return !availableButtonBars.contains(id)
        }.count
        if missingButtonBarCount > 0 {
            summaryLines.append("Button Bar: \(missingButtonBarCount) sessions reference unavailable sets and will use their folder or default set.")
        }
        var messages = plan.profiles.map { "Added session: " + $0.name }
        messages += backup.sessions.filter { selected.contains($0.id) && plan.existingIDs.contains($0.id) }
            .map { "Kept existing session: " + $0.name }
        messages += credentialResults
        messages.append("Restored \(restored) session passwords; existing passwords \(options.replacePasswords ? "may be replaced" : "kept").")
        messages.append("Added \(addedFolderCount) folders.")
        let buttonBarChange = incomingButtonBar.map {
            ConfigurationRestorePlan.ButtonBarChange(before: SendStringButtonStore.shared.checkpoint(), after: $0,
                                                    localSet: backup.restoredSettings?.localButtonSet)
        }
        if buttonBarChange != nil { messages.append("Replaced Button Bar.") }
        let vaultChange: ConfigurationRestorePlan.VaultChange?
        if let before, let candidate, candidate != before {
            vaultChange = .init(before: before, after: candidate)
        } else {
            vaultChange = nil
        }
        return ConfigurationRestorePlan(
            summary: summaryLines.joined(separator: "\n\n"), requiresCredentialApproval: !credentialLinks.isEmpty,
            settings: settings, highlights: highlights,
            restoredManualMode: restoredMode, source: restoreCatalog,
            catalog: ProfileCatalog(profiles: updated, folders: folders, folderColors: restoredFolderColors,
                                    folderIcons: restoredFolderIcons, manualOrder: restoredOrder),
            keys: keyLibrary.keys, externalBindings: externalBindings, additions: additions, records: records, bookmarks: bookmarks,
            vaultSource: before, vaultChange: vaultChange, buttonBarChange: buttonBarChange, messages: messages,
            result: "Import complete: \(plan.profiles.count) sessions added, \(restored) session passwords and \(processedShared) shared credentials processed.",
            passwordSummary: passwordSummary
        )
    }

    @discardableResult
    func applyRestore(_ plan: ConfigurationRestorePlan, approveCredentialLinks: Bool = false, progress: ((String) -> Void)? = nil) throws -> String {
        guard !plan.requiresCredentialApproval || approveCredentialLinks else {
            throw MutyError("Review and confirm new destinations for saved credentials before restoring.")
        }
        let buttons = SendStringButtonStore.shared
        let currentButtons = plan.buttonBarChange.map { _ in buttons.checkpoint() }
        guard !readOnly, restoreCatalog == plan.source, keyLibrary.keys == plan.keys,
              plan.bookmarks.map({ $0.before == SFTPBookmarks.shared.byDestination }) ?? true,
              currentButtons?.data == plan.buttonBarChange?.before.data,
              currentButtons?.loadError == plan.buttonBarChange?.before.loadError else {
            throw MutyError("Configuration changed. Review and confirm the restore again.")
        }
        for id in plan.externalBindings { try keyLibrary.verifyExternalBinding(id) }
        if let source = plan.vaultSource, try vault.snapshot() != source {
            throw MutyError("Password storage changed. Review and confirm the restore again.")
        }
        progress?("Saving restored configuration and selected credentials…")
        if let change = plan.vaultChange { try vault.replace(change.after) }
        do {
            if let change = plan.buttonBarChange { try buttons.restore(change.after) }
            try keyLibrary.install(plan.additions, records: plan.records) {
                if plan.catalog != plan.source { try store.save(plan.catalog) }
            }
            if let bookmarks = plan.bookmarks { SFTPBookmarks.shared.apply(bookmarks) }
        } catch {
            progress?("Save failed. Rolling back changes…")
            if let checkpoint = currentButtons { buttons.rollback(checkpoint) }
            if let change = plan.vaultChange {
                do { try vault.replace(change.before) }
                catch { throw MutyError("Import and password-vault rollback failed. Check password storage before retrying.") }
            }
            throw error
        }
        if plan.vaultChange != nil { tabs.forEach { $0.revokeAuthentication() } }
        profiles = plan.catalog.profiles
        emptyFolders = plan.catalog.folders
        folderColors = plan.catalog.folderColors
        folderIcons = plan.catalog.folderIcons
        manualOrder = plan.catalog.manualOrder
        if let bars = plan.buttonBarChange {
            let set = bars.localSet.flatMap { id in bars.after.sets.contains { $0.id == id } ? id : nil }
            UserDefaults.standard.set(set?.uuidString, forKey: Self.localShellButtonBarKey)
        }
        plan.settings?.apply(to: self)
        if let highlights = plan.highlights {
            OutputHighlightStore.shared.rules = highlights.rules
            OutputHighlightStore.shared.enabled = highlights.enabled
        }
        if let mode = plan.restoredManualMode {
            UserDefaults.standard.set(mode, forKey: Self.manualOrderKey)
        }
        if let progress {
            plan.messages.forEach(progress)
            progress(plan.result)
        } else { operationStatus = plan.result }
        return plan.passwordSummary
    }

    @discardableResult
    func importConfiguration(_ backup: ConfigurationBackup, selected: Set<UUID>, keyBindings: [UUID: UUID],
                             options: RestoreOptions = .init()) throws -> String {
        let plan = try prepareRestore(backup, selected: selected, keyBindings: keyBindings, options: options)
        return try applyRestore(plan)
    }

    func importSessions(_ imported: [SessionProfile], folders: [String]) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        var updated = profiles
        for profile in imported {
            guard !updated.contains(where: { $0.name == profile.name && $0.folder == profile.folder }) else { continue }
            updated.append(try profile.validated())
        }
        let updatedFolders = Array(Set(emptyFolders + folders)).sorted()
        try saveCatalog(updated, folders: updatedFolders)
        let added = updated.count - profiles.count
        profiles = updated; emptyFolders = updatedFolders
        showOperationStatus("Import complete: \(added) sessions added, \(imported.count - added) duplicates skipped.",
                            kind: added < imported.count ? .warning : .success)
    }

    private func validateJumpHost(_ p: SessionProfile) throws {
        if let jumpID = p.jumpHostID {
            guard let jump = profiles.first(where: { $0.id == jumpID }), jump.connectionType == .ssh,
                  jump.jumpHostID == nil, jump.id != p.id else { throw MutyError("Select one existing SSH jump host without another jump host.") }
        }
        if (p.jumpHostID != nil || p.connectionType != .ssh) && profiles.contains(where: { $0.jumpHostID == p.id }) {
            throw MutyError("This session is used as a jump host; nested jump hosts are not supported.")
        }
    }

    func save(_ value: SessionProfile, password: String, reuse: Bool, revokeActiveAuthentication: Bool = true) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only because loading failed. Fix the file and restart muty.") }
        var input = value
        if input.authentication.supportsPassword, let id = input.credentialID {
            try vault.ensureAvailable()
            input.user = try vault.credential(id).username; input.savePassword = false
        }
        var p = try input.validated()
        if p.authentication == .identityFile {
            p.savePassword = false
        }
        try validateJumpHost(p)
        let old = profiles.first { $0.id == p.id }
        let changed = old.map { !p.sameDestination(as: $0) } ?? false
        let authenticationChanged = old.map {
            $0.authentication != p.authentication || $0.keyID != p.keyID || $0.identityFile != p.identityFile || $0.credentialID != p.credentialID
        } ?? false
        guard !p.savePassword || !password.isEmpty || old?.savePassword == true else {
            throw MutyError("Enter a password or disable password saving.")
        }
        if changed && p.savePassword && password.isEmpty && !reuse {
            throw MutyError("For a new destination, enter a password or explicitly allow reusing the current password.")
        }
        guard password.utf8.count <= 1023, !password.contains("\n"), !password.contains("\r"), !password.contains("\0") else {
            throw MutyError("Password must be at most 1023 UTF-8 bytes and contain no newline or NUL.")
        }
        let shouldRevokeAuthentication = revokeActiveAuthentication &&
            (changed || authenticationChanged || !password.isEmpty || old?.savePassword != p.savePassword)
        let writesPassword = p.savePassword && !password.isEmpty
        if writesPassword { try preparePasswordStorage() }
        let previousSecret = writesPassword ? try passwordStore.read(id: p.id) : nil
        if writesPassword {
            try passwordStore.write(id: p.id, password: password, name: p.name, endpoint: p.endpoint)
        }
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == p.id }) { updated[index] = p }
        else { updated.append(p) }
        do { try saveCatalog(updated, folders: emptyFolders) }
        catch {
            guard writesPassword else { throw error }
            do {
                if let previousSecret { try passwordStore.write(id: p.id, password: previousSecret, name: old?.name ?? p.name, endpoint: old?.endpoint ?? p.endpoint) }
                else { try passwordStore.delete(id: p.id) }
            } catch {
                if shouldRevokeAuthentication { revokeAuthentication(for: [p.id]) }
                throw MutyError("Profile save and password storage rollback failed. Check profiles.json and item \(p.id).")
            }
            throw error
        }
        if shouldRevokeAuthentication {
            tabs.filter { $0.profile.id == p.id || $0.profile.jumpHostID == p.id }.forEach { $0.revokeAuthentication() }
        }
        profiles = updated; selectedProfile = p.id; selectedFolder = p.folder
        if old?.buttonBarSet != p.buttonBarSet {
            for tab in tabs where !tab.temporary && tab.profile.id == p.id { tab.buttonBarSelection = nil }
        }
    }

    var folders: [String] { Self.folderPaths(profiles, emptyFolders) }

    private static func folderPaths(_ profiles: [SessionProfile], _ emptyFolders: [String]) -> [String] {
        let paths = emptyFolders + profiles.compactMap { SessionProfile.canonicalFolder($0.folder) }
        var all = Set<String>()
        for path in paths {
            let components = path.split(separator: "/").map(String.init)
            for index in components.indices { all.insert(components[...index].joined(separator: "/")) }
        }
        return all.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    func profiles(in folder: String?) -> [SessionProfile] {
        profiles.filter { normalizedFolder($0.folder) == folder }
    }

    enum TreeItem: Identifiable {
        case folder(String)
        case session(SessionProfile)

        var id: String {
            switch self {
            case .folder(let path): return "muty-folder:" + path
            case .session(let profile): return "muty-session:" + profile.id.uuidString
            }
        }
    }

    func treeItems(in parent: String?, manual: Bool) -> [TreeItem] {
        let children = folders.filter {
            $0.split(separator: "/").dropLast().joined(separator: "/") == (parent ?? "")
        }
        let sessions = profiles(in: parent).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let items = children.map(TreeItem.folder) + sessions.map(TreeItem.session)
        guard manual, let keys = manualOrder[parent ?? ""] else { return items }
        // Unranked entries follow the saved siblings in their normal name order.
        var remaining = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let ordered = keys.compactMap { remaining.removeValue(forKey: $0) }
        return ordered + items.filter { remaining[$0.id] != nil }
    }

    private func mergeTreeOrder(_ incoming: [String: [String]], source: ConfigurationBackup, mapping: [UUID: UUID],
                                profiles: [SessionProfile], folders: [String], restoreAll: Bool) -> [String: [String]] {
        // Match the tree's default order, including implicit parent folders.
        var groups = [String: [String]]()
        for path in Self.folderPaths(profiles, folders) {
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            groups[parent, default: []].append(TreeItem.folder(path).id)
        }
        for profile in profiles.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            groups[normalizedFolder(profile.folder) ?? "", default: []].append(TreeItem.session(profile).id)
        }

        let existing = Set(self.profiles.map { TreeItem.session($0).id } + self.folders.map { TreeItem.folder($0).id })
        let sessions = Dictionary(uniqueKeysWithValues: mapping.map {
            ("muty-session:" + $0.key.uuidString, "muty-session:" + $0.value.uuidString)
        })
        let paths = source.folders + source.sessions.compactMap { normalizedFolder($0.folder) }
        let imported = Set(sessions.values).union(Self.folderPaths([], paths).map { TreeItem.folder($0).id })
        var result = [String: [String]]()
        for (parent, items) in groups {
            // Only admit selected sessions and real children of this parent, at most once.
            var remaining = Set(items)
            let saved = (incoming[parent] ?? []).compactMap { key in
                key.hasPrefix("muty-folder:") && imported.contains(key) ? key : sessions[key]
            }
            let local = manualOrder[parent] ?? []
            let candidates: [String]
            if restoreAll {
                // Preserve local-only rows when restoring into a populated catalog.
                candidates = saved + items.filter { imported.contains($0) } + local + items
            } else {
                candidates = (local + items).filter { existing.contains($0) } + saved + items
            }
            let ordered = candidates.filter { remaining.remove($0) != nil }
            if ordered != items || !saved.isEmpty || (!restoreAll && manualOrder[parent] != nil) {
                result[parent] = ordered
            }
        }
        return result
    }

    func reorderTreeItem(_ source: String, relativeTo target: String, after: Bool, in parent: String?) {
        guard !readOnly, source != target else { return }
        var keys = treeItems(in: parent, manual: true).map(\.id)
        guard let from = keys.firstIndex(of: source) else { return }
        keys.remove(at: from)
        guard let index = keys.firstIndex(of: target) else { return }
        keys.insert(source, at: index + (after ? 1 : 0))
        var updated = manualOrder
        updated[parent ?? ""] = keys
        do { try saveCatalog(profiles, folders: emptyFolders, order: updated) }
        catch { errorMessage = error.localizedDescription }
    }

    func copySessionItems(_ rows: Set<SessionRowID>, cut: Bool) {
        guard !readOnly else { return }
        let roots = rows.compactMap { $0.location == .folder ? $0.folderPath : nil }.sorted()
        let rootFolders = roots.filter { path in !roots.contains { $0 != path && path.hasPrefix($0 + "/") } }
        let ids = Set(rows.compactMap(\.profileID))
        let selected = profiles.filter { profile in
            ids.contains(profile.id) || rootFolders.contains { folder in
                profile.folder == folder || profile.folder?.hasPrefix(folder + "/") == true
            }
        }
        guard !selected.isEmpty || !rootFolders.isEmpty else { return }
        let jumpIDs = Set(selected.compactMap(\.jumpHostID))
        sessionClipboard = SessionClipboard(profiles: selected, roots: rootFolders,
            folders: folders.filter { path in rootFolders.contains { path == $0 || path.hasPrefix($0 + "/") } }, cut: cut,
            jumpProfiles: profiles.filter { jumpIDs.contains($0.id) },
            folderIcons: folderIcons.filter { path, _ in rootFolders.contains { path == $0 || path.hasPrefix($0 + "/") } })
    }
    @discardableResult
    func pasteSessionItems(into destination: String?) -> String? {
        guard !readOnly, let clipboard = sessionClipboard else { return nil }
        do {
            guard destination == nil || folders.contains(destination!) else { throw MutyError("The destination folder no longer exists.") }
            // Unlock before validating the snapshot. The modal dialog can process other events.
            if !clipboard.cut && clipboard.profiles.contains(where: { $0.savePassword && $0.credentialID == nil }) {
                try preparePasswordStorage()
            }
            let plan = try clipboard.plan(profiles: profiles, folders: folders, destination: destination)
            guard !plan.added.isEmpty || plan.folders != folders || plan.profiles != profiles else { return nil }
            var written: [UUID] = []
            do {
                for pair in plan.added where pair.copy.savePassword && pair.copy.credentialID == nil {
                    guard let secret = try passwordStore.read(id: pair.source) else { throw MutyError("A saved password is missing. Nothing was pasted.") }
                    try passwordStore.write(id: pair.copy.id, password: secret, name: pair.copy.name, endpoint: pair.copy.endpoint)
                    written.append(pair.copy.id)
                }
                try saveFolderChanges(plan.profiles, folders: plan.folders, mapping: plan.movedFolders, copiedIcons: Dictionary(uniqueKeysWithValues: clipboard.folderIcons.compactMap { path, icon in
                    FolderPaths.moved(path, using: plan.copiedFolders).map { ($0, icon) }
                }))
            } catch {
                var rollbackFailed = false
                for id in written { do { try passwordStore.delete(id: id) } catch { rollbackFailed = true } }
                if rollbackFailed { throw MutyError("Paste failed and copied-password cleanup failed. Original sessions were not changed.") }
                throw error
            }
            profiles = plan.profiles; emptyFolders = plan.folders; selectedFolder = destination
            if clipboard.cut { sessionClipboard = nil }
            let folderCount = clipboard.roots.count
            let sessionCount = clipboard.profiles.filter { profile in
                guard let folder = profile.folder else { return true }
                return !clipboard.roots.contains { FolderPaths.contains(folder, in: $0) }
            }.count
            let count = folderCount + sessionCount
            let noun: String
            if folderCount == 0 { noun = count == 1 ? "session" : "sessions" }
            else if sessionCount == 0 { noun = count == 1 ? "folder" : "folders" }
            else { noun = "items" }
            let action = clipboard.cut ? "moved" : "pasted"
            return "\(count) \(noun) \(action)"
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
    func createFolder(_ name: String) {
        let value = SessionProfile.canonicalFolder(name) ?? ""
        guard !value.isEmpty, value != "__favorites", !readOnly else { return }
        guard !folders.contains(where: { $0.localizedCaseInsensitiveCompare(value) == .orderedSame }) else {
            errorMessage = "A folder with that name already exists."
            return
        }
        do {
            let names = emptyFolders + [value]
            try saveCatalog(profiles, folders: names)
            emptyFolders = names
            selectedFolder = value
        } catch { errorMessage = error.localizedDescription }
    }

    private func saveFolderChanges(_ profiles: [SessionProfile], folders: [String], mapping: [String: String], copiedIcons: [String: String] = [:]) throws {
        let updatedColors = FolderPaths.moveAssignments(folderColors, using: mapping)
        let updatedIcons = FolderPaths.moveAssignments(folderIcons, using: mapping).merging(copiedIcons) { _, copied in copied }
        guard !mapping.isEmpty else {
            try saveCatalog(profiles, folders: folders, folderColors: updatedColors, folderIcons: updatedIcons)
            folderColors = updatedColors
            folderIcons = updatedIcons
            return
        }
        let buttons = SendStringButtonStore.shared
        let updated = try buttons.movingFolders(mapping)
        let checkpoint = buttons.checkpoint()
        try buttons.replace(updated)
        let movedOrder = FolderPaths.moveAssignments(manualOrder, using: mapping).mapValues { keys in
            keys.map { key in
                guard key.hasPrefix("muty-folder:"),
                      let path = FolderPaths.moved(String(key.dropFirst("muty-folder:".count)), using: mapping) else { return key }
                return "muty-folder:" + path
            }
        }
        do { try saveCatalog(profiles, folders: folders, folderColors: updatedColors, folderIcons: updatedIcons, order: movedOrder) }
        catch { buttons.rollback(checkpoint); throw error }
        folderColors = updatedColors
        folderIcons = updatedIcons
    }

    func renameFolder(_ folder: String, to name: String) {
        let value = SessionProfile.canonicalFolder(name) ?? ""
        guard !value.isEmpty, value != "__favorites", !value.hasPrefix(folder + "/"), !readOnly else { return }
        guard !folders.contains(where: {
            $0 != folder && $0.localizedCaseInsensitiveCompare(value) == .orderedSame
        }) else {
            errorMessage = "A folder with that name already exists."
            return
        }
        var updated = profiles
        let mapping = [folder: value]
        for index in updated.indices {
            if let path = updated[index].folder, let target = FolderPaths.moved(path, using: mapping) {
                updated[index].folder = target
            }
        }
        do {
            let names = Array(Set(folders.map { FolderPaths.moved($0, using: mapping) ?? $0 } + [value]))
            try saveFolderChanges(updated, folders: names, mapping: mapping)
            profiles = updated; emptyFolders = names; selectedFolder = value
        } catch { errorMessage = error.localizedDescription }
    }

    func deleteFolder(_ folder: String) {
        guard !readOnly, confirm("Delete Folder?", text: "All sessions in this folder and its subfolders will be moved to Unfiled. No sessions or passwords will be deleted.") else { return }
        var updated = profiles
        for index in updated.indices where updated[index].folder == folder || updated[index].folder?.hasPrefix(folder + "/") == true {
            updated[index].folder = nil
        }
        do {
            let names = folders.filter { $0 != folder && !$0.hasPrefix(folder + "/") }
            let colors = folderColors.filter { $0.key != folder && !$0.key.hasPrefix(folder + "/") }
            let icons = folderIcons.filter { $0.key != folder && !$0.key.hasPrefix(folder + "/") }
            try saveCatalog(updated, folders: names, folderColors: colors, folderIcons: icons)
            folderColors = colors
            folderIcons = icons
            profiles = updated; emptyFolders = names; selectedFolder = nil
        } catch { errorMessage = error.localizedDescription }
    }

    func move(_ profile: SessionProfile, to folder: String?) {
        guard !readOnly, let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var updated = profiles
        updated[index].folder = SessionProfile.canonicalFolder(folder)
        persist(updated)
    }

    @discardableResult
    func dropSessions(_ values: [String], into folder: String?) -> Bool {
        guard !readOnly else { return false }
        let ids = values.compactMap { value -> UUID? in
            guard value.hasPrefix("muty-session:") else { return nil }
            return UUID(uuidString: String(value.dropFirst("muty-session:".count)))
        }
        let draggedFolders = values.compactMap { value -> String? in
            guard value.hasPrefix("muty-folder:") else { return nil }
            return String(value.dropFirst("muty-folder:".count))
        }
        guard ids.count + draggedFolders.count == values.count else { return false }
        if !draggedFolders.isEmpty {
            return moveDraggedFolders(Set(draggedFolders), sessions: Set(ids), into: folder)
        }
        guard !ids.isEmpty, ids.allSatisfy({ id in profiles.contains { $0.id == id } }) else { return false }
        var updated = profiles
        for index in updated.indices where ids.contains(updated[index].id) {
            updated[index].folder = SessionProfile.canonicalFolder(folder)
        }
        return persist(updated)
    }

    private func moveDraggedFolders(_ paths: Set<String>, sessions: Set<UUID>, into destination: String?) -> Bool {
        let currentFolders = folders
        guard paths.allSatisfy(currentFolders.contains),
              sessions.isSubset(of: Set(profiles.map(\.id))),
              destination.map(currentFolders.contains) ?? true else { return false }
        let roots = paths.filter { path in
            !paths.contains { path.hasPrefix($0 + "/") }
        }
        if let destination, roots.contains(where: { destination == $0 || destination.hasPrefix($0 + "/") }) {
            return false
        }
        let movingRoots = roots.filter { path in
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            return parent != (destination ?? "")
        }
        let movingSessions = profiles.filter { sessions.contains($0.id) && $0.folder != destination }
        guard !movingRoots.isEmpty || !movingSessions.isEmpty else { return false }
        let move = SessionClipboard(profiles: movingSessions, roots: movingRoots.sorted(), folders: [], cut: true)
        do {
            let plan = try move.plan(profiles: profiles, folders: currentFolders, destination: destination)
            try saveFolderChanges(plan.profiles, folders: plan.folders, mapping: plan.movedFolders)
            profiles = plan.profiles
            emptyFolders = plan.folders
            selectedFolder = destination
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func toggleFavorite(_ profile: SessionProfile) {
        guard !readOnly, let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var updated = profiles
        updated[index].favorite.toggle()
        persist(updated)
    }

    func duplicate(_ profile: SessionProfile) {
        var copy = profile
        copy.id = UUID()
        copy.name += " Copy"
        copy.favorite = false
        copy.savePassword = false
        guard !readOnly else { return }
        guard persist(profiles + [copy]) else { return }
        selectedProfile = copy.id
        editing = ProfileDraft(copy)
    }

    func duplicateTab(_ connection: SSHConnection) {
        if connection.profile.connectionType == .files {
            openLocalFiles(copying: connection)
        } else if connection.temporary {
            let previousCount = tabs.count
            connect(connection.profile, manual: connection.manual, temporary: true, shellDirectory: connection.shellDirectory)
            if tabs.count == previousCount + 1 {
                tabs.last?.buttonBarSelection = connection.buttonBarSelection
            }
        } else if let current = profiles.first(where: { $0.id == connection.profile.id }) {
            if !current.sameDestination(as: connection.profile) {
                guard confirm("Destination Changed", text: "Duplicate will connect to \(current.endpoint).") else { return }
            }
            connect(current, manual: connection.manual)
        } else { errorMessage = "The session profile was deleted." }
    }

    func reorderTabs(from source: UUID, to destination: UUID) {
        guard let from = tabs.firstIndex(where: { $0.id == source }),
              let to = tabs.firstIndex(where: { $0.id == destination }), from != to else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: to)
    }

    func saveTemporaryProfile(_ connection: SSHConnection) {
        guard connection.temporary else { return }
        var draft = connection.profile
        draft.id = UUID()
        draft.savePassword = false
        editing = ProfileDraft(new: draft, fromTemporaryTab: true)
    }

    @discardableResult
    func updateTemporaryTab(_ connection: SSHConnection, profile value: SessionProfile) throws -> Bool {
        guard connection.temporary, !reconnectingTabs.contains(connection.id), tabs.contains(where: { $0.id == connection.id }) else {
            throw MutyError("Temporary session is no longer open.")
        }
        var updated = value
        updated.id = connection.profile.id
        updated.savePassword = false
        if !updated.authentication.supportsPassword { updated.credentialID = nil }
        updated = try effectiveProfile(updated).validated()
        let original = connection.profile
        let transportChanged = updated.connectionType != original.connectionType ||
            updated.host != original.host || updated.port != original.port || updated.user != original.user ||
            updated.jumpHostID != original.jumpHostID || updated.authentication != original.authentication ||
            updated.keyID != original.keyID || updated.identityFile != original.identityFile ||
            updated.credentialID != original.credentialID ||
            updated.sshEnabled != original.sshEnabled || updated.sftpEnabled != original.sftpEnabled ||
            updated.forwards != original.forwards || updated.tunnelOnly != original.tunnelOnly ||
            (updated.connectionType.usesSSH && updated.allowLegacySHA1 != original.allowLegacySHA1) ||
            updated.x11Forwarding != original.x11Forwarding
        if transportChanged {
            guard confirmSessionSettings("Apply Temporary Tab Settings?", text: "This tab will restart with the updated connection settings.") else { return false }
            let tunnelOverrides = updated.sameDestination(as: original) && updated.jumpHostID == original.jumpHostID
                ? connection.tunnelStartOverrides(for: updated.forwards) : [:]
            afterDisconnect(connection) { [self] in
                let replacement = SSHConnection(profile: updated, manual: connection.manual, temporary: true,
                                                credentials: passwordStore, transferQueueID: updated.sameDestination(as: original) ? connection.transferQueueID : UUID())
                replacement.initialTunnelStartOverrides = tunnelOverrides
                configurePasswordSaving(replacement)
                replaceTab(connection, with: replacement)
                if updated.buttonBarSet != original.buttonBarSet { replacement.buttonBarSelection = nil }
            }
        } else {
            if updated.buttonBarSet != original.buttonBarSet { connection.buttonBarSelection = nil }
            connection.profile = updated
            connection.setTheme(updated.terminalTheme ?? UserDefaults.standard.string(forKey: "terminalTheme") ?? TerminalColorScheme.mutyDark.rawValue)
        }
        return true
    }

    @discardableResult
    private func persist(_ updated: [SessionProfile]) -> Bool {
        guard !readOnly else { return false }
        do {
            try saveCatalog(updated, folders: emptyFolders)
            profiles = updated
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func normalizedFolder(_ value: String?) -> String? {
        SessionProfile.canonicalFolder(value)
    }

    func lockPasswordStorage() {
        tabs.forEach { $0.revokeAuthentication() }
        vault.lock()
    }

    private func preparePasswordStorage() throws {
        if passwordStore is VaultStore { try vault.ensureAvailable() }
    }

    func effectiveProfile(_ value: SessionProfile) throws -> SessionProfile {
        var profile = value
        if profile.connectionType.usesSSH && profile.authentication.supportsPassword {
            if let id = profile.credentialID {
                try vault.ensureAvailable()
                let credential = try vault.credential(id)
                profile.user = credential.username; profile.savePassword = true
            } else if profile.savePassword && !vault.needsSetup { try preparePasswordStorage() }
        }
        return profile
    }

    func saveSharedCredential(_ credential: SavedCredential, excludingConnection: UUID? = nil) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        try vault.ensureAvailable()
        let credential = try credential.validated()
        let before = try vault.snapshot()
        let affected = Set(profiles.filter { $0.credentialID == credential.id }.map(\.id))
        var updated = profiles
        for index in updated.indices where affected.contains(updated[index].id) { updated[index].user = credential.username }
        try vault.saveCredential(credential)
        do { try saveCatalog(updated, folders: emptyFolders) }
        catch {
            do { try vault.replace(before) }
            catch { throw MutyError("Session update and credential rollback failed. Check password storage before retrying.") }
            throw error
        }
        tabs.filter { $0.id != excludingConnection && (affected.contains($0.profile.id) || $0.profile.jumpHostID.map(affected.contains) == true) }.forEach { $0.revokeAuthentication() }
        profiles = updated
    }

    func deleteSharedCredential(_ id: UUID) {
        guard !readOnly else { errorMessage = "Profiles are read-only; credential references cannot be verified."; return }
        let dependents = profiles.filter { $0.credentialID == id }
        guard dependents.isEmpty else {
            errorMessage = "Credential is used by: " + dependents.map(\.name).joined(separator: ", ") + ". Unlink these sessions first."
            return
        }
        guard confirm("Delete Shared Credential?", text: "The saved username and password will be removed.", action: "Delete") else { return }
        do { try vault.ensureAvailable(); try vault.deleteCredential(id) }
        catch { errorMessage = error.localizedDescription }
    }

    private func saveAuthenticatedPassword(for original: SessionProfile, secret: String, connectionID: UUID) throws {
        guard var current = profiles.first(where: { $0.id == original.id }),
              current.credentialID == original.credentialID,
              try effectiveProfile(current).sameDestination(as: original) else { throw MutyError("Session settings changed.") }
        if let id = current.credentialID {
            var credential = try vault.credential(id)
            let count = profiles.filter { $0.credentialID == id }.count
            guard confirm("Update Shared Password?", text: "This changes \(credential.title) for \(count) linked sessions.", action: "Update") else { return }
            credential.password = secret
            try saveSharedCredential(credential, excludingConnection: connectionID)
        } else {
            current.savePassword = true
            try save(current, password: secret, reuse: false, revokeActiveAuthentication: false)
        }
    }

    private func tracksUnreadOutput(_ connection: SSHConnection) -> Bool {
        // A background local shell's initial prompt is part of opening the tab.
        guard connection.profile.connectionType != .localShell || connection.hasDisplayedTerminal else { return false }
        let visible = splitGroups.isEmpty ? selectedTab == connection.id : splitGroups.contains { $0.selected == connection.id }
        return !visible && !connection.hasUnreadOutput && tabs.contains(where: { $0.id == connection.id })
    }

    func noteTerminalOutput(_ connection: SSHConnection) {
        if tracksUnreadOutput(connection) { connection.hasUnreadOutput = true }
    }

    private func clearVisibleOutputIndicators() {
        let visible = splitGroups.isEmpty ? Set([selectedTab].compactMap { $0 }) : Set(splitGroups.compactMap(\.selected))
        for tab in tabs where visible.contains(tab.id) {
            tab.terminal.markOutputRead()
            if tab.hasUnreadOutput { tab.hasUnreadOutput = false }
        }
    }

    private func configurePasswordSaving(_ connection: SSHConnection) {
        let tabID = connection.id
        connection.onTransportFailure = { [weak self] in self?.transportFailed(tabID) }
        connection.keyLibrary = keyLibrary
        connection.onSaveKeyPassphrase = { [weak self] id, secret in
            guard let self else { throw MutyError("Key library is unavailable.") }
            try self.keyLibrary.savePassphrase(secret, for: id)
        }
        connection.onLogNotice = { [weak self] message, url in
            guard let self, shutdownErrors == nil, operationNotice?.kind != .progress else { return }
            operationNotice = OperationNotice(message: message, kind: .success, logURL: url)
        }
        connection.onLogError = { [weak self] message in self?.reportCleanupError(message) }
        connection.terminal.tracksUnreadOutput = { [weak self, weak connection] in
            guard let self, let connection else { return false }
            return self.tracksUnreadOutput(connection)
        }
        connection.onTerminalOutput = { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.noteTerminalOutput(connection)
        }
        connection.onSFTPReady = { [weak self, weak connection] in
            guard let self, let connection, connection.restoreSFTPOnReady else { return }
            connection.restoreSFTPOnReady = false
            connection.openFileBrowser(app: self)
        }
        connection.onTerminalShown = { [weak self] in self?.clearVisibleOutputIndicators() }
        let connectionID = connection.id
        connection.resolveJumpProfile = { [weak self] id in
            guard let self, let node = self.profiles.first(where: { $0.id == id }) else { throw MutyError("Jump host was deleted. Select another session.") }
            return try self.effectiveProfile(node)
        }
        connection.onSaveJumpPassword = { [weak self] original, secret in
            try self?.saveAuthenticatedPassword(for: original, secret: secret, connectionID: connectionID)
        }
        guard !connection.temporary else { return }
        let original = connection.profile
        connection.onSavePassword = { [weak self] secret in
            try self?.saveAuthenticatedPassword(for: original, secret: secret, connectionID: connectionID)
        }
    }

    func openLocalShell(in directory: String? = nil) {
        var profile = SessionProfile()
        profile.connectionType = .localShell
        profile.name = "Local Shell"
        connect(profile, temporary: true, shellDirectory: directory)
    }

    func connect(_ value: SessionProfile, manual: Bool = false, temporary: Bool = false,
                 promptForPassword: Bool = false, shellDirectory: String? = nil) {
        let profile: SessionProfile
        do { profile = try effectiveProfile(value) }
        catch { errorMessage = error.localizedDescription; return }
        let connection = SSHConnection(profile: profile, manual: manual, temporary: temporary, credentials: passwordStore,
                                       ignoreSavedPassword: promptForPassword, shellDirectory: shellDirectory)
        if temporary, profile.connectionType == .localShell, profile.buttonBarSet == nil,
           let selection = UserDefaults.standard.string(forKey: Self.localShellButtonBarKey) {
            connection.buttonBarSelection = UUID(uuidString: selection).map(ButtonBarSelection.named) ?? .defaultSet
        }
        configurePasswordSaving(connection)
        tabs.append(connection); selectTab(connection.id)
    }

    func openLocalFiles(copying source: SSHConnection? = nil) {
        var profile = SessionProfile()
        profile.connectionType = .files
        profile.name = "Files"
        let connection = SSHConnection(profile: profile, manual: false, temporary: true,
                                       credentials: passwordStore)
        connection.tabName = source?.tabName
        configurePasswordSaving(connection)
        tabs.append(connection)
        connection.openFileBrowser(app: self, initialDirectories: source?.fileBrowser.map { ($0.localPath, $0.remotePath) })
        selectTab(connection.id)
    }

    func close(_ connection: SSHConnection) {
        if connection.profile.connectionType == .files {
            let message = connection.hasActiveFilesOperation ? "The active file operation will be cancelled." : ""
            guard confirm("Close Files Tab?", text: message, action: "Close Tab") else { return }
        } else {
            guard !connection.running || confirm("Close Connection?", text: connection.profile.endpoint) else { return }
        }
        cancelPendingReconnect(connection.id)
        connection.disconnect()
        let index = tabs.firstIndex { $0.id == connection.id } ?? 0
        tabs.removeAll { $0.id == connection.id }
        releaseUnusedTransferQueues()
        if let group = splitGroups.firstIndex(where: { $0.tabs.contains(connection.id) }) {
            splitGroups[group].remove(connection.id)
        }
        if tabs.isEmpty { resetSplit() }
        if selectedTab == connection.id {
            selectedTab = splitGroups.isEmpty
                ? (tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id)
                : splitGroups[activeSplitIndex].selected
        }
        clearVisibleOutputIndicators()
    }

    @ObservationIgnored private var reconnectingTabs: Set<UUID> = []

    private func reconnectProfiles(for connection: SSHConnection) throws -> (SessionProfile, SessionProfile?) {
        guard let saved = connection.temporary ? connection.profile : profiles.first(where: { $0.id == connection.profile.id }) else {
            throw MutyError("The session profile was deleted. Create a new connection.")
        }
        let target = try effectiveProfile(saved)
        let jump = try target.jumpHostID.map { id in
            guard let profile = profiles.first(where: { $0.id == id }) else {
                throw MutyError("Jump host was deleted. Select another session.")
            }
            return try effectiveProfile(profile)
        }
        return (target, jump)
    }

    func reconnect(_ connection: SSHConnection, manual: Bool = false, promptForPassword: Bool = false, automatic: Bool = false) {
        cancelPendingReconnect(connection.id)
        guard !reconnectingTabs.contains(connection.id), tabs.contains(where: { $0.id == connection.id }) else { return }
        let latest: SessionProfile
        let jump: SessionProfile?
        do { (latest, jump) = try reconnectProfiles(for: connection) }
        catch { errorMessage = error.localizedDescription; return }
        let jumpChanged = jump.map { current in
            connection.connectedJumpProfile.map { !current.sameDestination(as: $0) } ?? false
        } ?? false
        let destinationChanged = !latest.sameDestination(as: connection.profile) || jumpChanged
        if automatic && (destinationChanged || connection.running) { return }
        if destinationChanged {
            let route = jump.map { " via " + $0.endpoint } ?? ""
            guard confirm("Destination Changed", text: "New destination: \(latest.endpoint)\(route). Pending transfers from the previous connection will not resume.") else { return }
        } else if connection.running {
            guard confirm("Reconnect?", text: "The current connection will be closed.") else { return }
        }
        guard tabs.contains(where: { $0.id == connection.id }) else { return }
        let tunnelOverrides = destinationChanged ? [:] : connection.tunnelStartOverrides(for: latest.forwards)
        afterDisconnect(connection) { [self] in
            // SFTP cleanup may have yielded while the user edited either profile.
            do {
                guard try reconnectProfiles(for: connection) == (latest, jump) else {
                    errorMessage = "Session or jump host settings changed. Reconnect again to use the current settings."
                    return
                }
            } catch { errorMessage = error.localizedDescription; return }
            let replacement = SSHConnection(profile: latest, manual: manual || connection.manual, temporary: connection.temporary, credentials: passwordStore, ignoreSavedPassword: promptForPassword || connection.ignoreSavedPassword, transferQueueID: destinationChanged ? UUID() : connection.transferQueueID,
                                            shellDirectory: connection.shellDirectory)
            replacement.initialTunnelStartOverrides = tunnelOverrides
            configurePasswordSaving(replacement)
            replaceTab(connection, with: replacement, select: !automatic || selectedTab == connection.id)
        }
    }

    private func afterDisconnect(_ connection: SSHConnection, onCancel: @escaping () -> Void = {}, action: @escaping () -> Void) {
        reconnectingTabs.insert(connection.id)
        connection.disconnect()
        if connection.disconnectFinished {
            reconnectingTabs.remove(connection.id)
            guard tabs.contains(where: { $0.id == connection.id }) else { onCancel(); return }
            action()
            return
        }
        Task {
            defer { reconnectingTabs.remove(connection.id) }
            await connection.waitForDisconnect()
            guard reconnectingTabs.contains(connection.id), tabs.contains(where: { $0.id == connection.id }) else { onCancel(); return }
            action()
        }
    }

    private func replaceTab(_ connection: SSHConnection, with replacement: SSHConnection, select: Bool = true) {
        guard let index = tabs.firstIndex(where: { $0.id == connection.id }) else { replacement.disconnect(); return }
        replacement.tabName = connection.tabName
        if replacement.profile.sameDestination(as: connection.profile) { replacement.inheritLastLog(from: connection) }
        replacement.buttonBarSelection = connection.buttonBarSelection
        replacement.restoreSFTPOnReady = (connection.restoreSFTPOnReady || connection.showingSFTP)
            && (replacement.profile.connectionType == .files || (replacement.profile.connectionType.usesSSH && replacement.profile.sftpEnabled && !replacement.profile.tunnelOnly))
            && replacement.profile.sameDestination(as: connection.profile)
        replacement.showingSFTP = replacement.restoreSFTPOnReady
        if let group = splitGroups.firstIndex(where: { $0.tabs.contains(connection.id) }),
           let position = splitGroups[group].tabs.firstIndex(of: connection.id) {
            splitGroups[group].tabs[position] = replacement.id
            if splitGroups[group].selected == connection.id { splitGroups[group].selected = replacement.id }
        }
        if editingTab == connection.id { editingTab = replacement.id }
        tabs[index] = replacement
        releaseUnusedTransferQueues()
        if select { selectTab(replacement.id) }
    }

    func forgetBulkSavedPasswords(_ request: BulkEditRequest) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        guard !request.profiles.isEmpty,
              request.profiles.allSatisfy({ profiles.contains($0) }) else {
            throw MutyError("Sessions changed. Close and reopen Bulk Edit.")
        }
        let affected = request.profiles.filter { $0.connectionType.usesSSH }
        guard !affected.isEmpty else { throw MutyError("No SSH sessions selected.") }
        let ids = Set(affected.map(\.id))
        var secrets: [UUID: String] = [:]
        try preparePasswordStorage()
        for profile in affected {
            secrets[profile.id] = try passwordStore.read(id: profile.id)
        }
        var updated = profiles
        for index in updated.indices where ids.contains(updated[index].id) {
            updated[index].savePassword = false
            updated[index].credentialID = nil
        }
        var deleted: [SessionProfile] = []
        do {
            for profile in affected {
                try passwordStore.delete(id: profile.id)
                deleted.append(profile)
            }
            try saveCatalog(updated, folders: emptyFolders)
        } catch {
            let originalError = error
            var rollbackFailed = false
            for profile in deleted {
                guard let secret = secrets[profile.id] else { continue }
                do { try passwordStore.write(id: profile.id, password: secret, name: profile.name, endpoint: profile.endpoint) }
                catch { rollbackFailed = true }
            }
            if rollbackFailed {
                revokeAuthentication(for: ids)
                throw MutyError("Password deletion rollback failed. Check saved passwords for the selected sessions.")
            }
            throw originalError
        }
        revokeAuthentication(for: ids)
        profiles = updated
    }

    private func revokeAuthentication(for profileIDs: Set<UUID>) {
        tabs.filter { profileIDs.contains($0.profile.id) || $0.profile.jumpHostID.map(profileIDs.contains) == true }
            .forEach { $0.revokeAuthentication() }
    }

    func replaceSavedPassword(for original: SessionProfile, with password: String) throws {
        guard !readOnly else { throw MutyError("Profiles are read-only.") }
        try VaultStore.validatePassword(password)
        try preparePasswordStorage()
        guard let profile = profiles.first(where: { $0.id == original.id }),
              profile.connectionType.usesSSH, profile.authentication.supportsPassword,
              profile.savePassword, profile.credentialID == nil, original.credentialID == nil,
              profile.sameDestination(as: original) else {
            throw MutyError("Session settings changed. Reopen the session and try again.")
        }
        try passwordStore.write(id: profile.id, password: password, name: profile.name, endpoint: profile.endpoint)
        revokeAuthentication(for: [profile.id])
    }

    @discardableResult
    func forgetSavedPassword(_ value: SessionProfile) -> Bool {
        guard !readOnly, let index = profiles.firstIndex(where: { $0.id == value.id }) else { return false }
        let profile = profiles[index]
        if profile.credentialID != nil {
            guard confirm("Unlink Shared Credential?", text: "The shared credential will be kept. This session will ask for its own password.", action: "Unlink") else { return false }
            var updated = profiles; updated[index].credentialID = nil; updated[index].savePassword = false
            do {
                try saveCatalog(updated, folders: emptyFolders)
                tabs.filter { $0.profile.id == profile.id }.forEach { $0.revokeAuthentication() }
                profiles = updated; return true
            } catch { errorMessage = error.localizedDescription; return false }
        }
        guard confirm("Forget Saved Password?", text: profile.name + "\n" + profile.endpoint + "\n\nThe next connection will ask for a password.", action: "Forget Password") else { return false }
        do {
            try preparePasswordStorage()
            let secret = try passwordStore.read(id: profile.id)
            try passwordStore.delete(id: profile.id)
            var updated = profiles; updated[index].savePassword = false
            do { try saveCatalog(updated, folders: emptyFolders) }
            catch {
                do {
                    if let secret { try passwordStore.write(id: profile.id, password: secret, name: profile.name, endpoint: profile.endpoint) }
                } catch {
                    revokeAuthentication(for: [profile.id])
                    throw MutyError("Password deletion and rollback failed. Re-enter the password for " + profile.endpoint)
                }
                throw error
            }
            revokeAuthentication(for: [profile.id])
            profiles = updated
            return true
        } catch { errorMessage = error.localizedDescription; return false }
    }

    private(set) var deletingSessionItems = false

    func deleteSelectedItems(_ rows: Set<SessionRowID>) {
        guard !readOnly else { return }
        deletingSessionItems = true
        defer { deletingSessionItems = false }
        let selectedIDs = Set(rows.compactMap(\.profileID))
        let folderRows = rows.filter { $0.location == .folder }
        let includesRoot = folderRows.contains { $0.folderPath == nil }
        let paths = folderRows.compactMap(\.folderPath)
        func inSelectedFolder(_ path: String?) -> Bool {
            if includesRoot { return true }
            guard let path else { return false }
            return paths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let affected = profiles.filter { selectedIDs.contains($0.id) || inSelectedFolder($0.folder) }
        let ids = Set(affected.map(\.id))
        let removedFolders = folders.filter { inSelectedFolder($0) }
        guard !affected.isEmpty || !removedFolders.isEmpty else { return }
        let dependents = profiles.filter { !ids.contains($0.id) && $0.jumpHostID.map(ids.contains) == true }
        guard dependents.isEmpty else {
            errorMessage = "Selected jump hosts are used by sessions outside the selection: "
                + dependents.map(\.name).joined(separator: ", ") + ". Change their Jump Host first."
            return
        }
        let names = affected.prefix(10).map { profile in
            (profile.folder.map { $0 + "/" } ?? "") + profile.name
        }.joined(separator: "\n")
        guard confirm("Delete Selected Items?",
            text: "\(affected.count) sessions and \(removedFolders.count) folders will be deleted, including saved passwords.\n\n"
                + names + (affected.count > 10 ? "\n…" : "")
                + "\n\nActive connections stay open. This cannot be undone.", action: "Delete") else { return }
        let keptFolders = folders.filter { !inSelectedFolder($0) }
        let keptColors = folderColors.filter { !inSelectedFolder($0.key) }
        let keptIcons = folderIcons.filter { !inSelectedFolder($0.key) }
        let updated = profiles.filter { !ids.contains($0.id) }
        var originals: [(SessionProfile, String?)] = []
        var changed: [(SessionProfile, String?)] = []
        do {
            if !vault.needsSetup { try preparePasswordStorage() }
            // Read all originals before any deletion so a denied password storage request changes nothing.
            for profile in affected where profile.connectionType.usesSSH {
                originals.append((profile, try passwordStore.read(id: profile.id)))
            }
            do {
                for original in originals {
                    changed.append(original)
                    try passwordStore.delete(id: original.0.id)
                }
                try saveCatalog(updated, folders: keptFolders, folderColors: keptColors, folderIcons: keptIcons)
            } catch {
                let failure = error
                var failed: [String] = []
                for (profile, secret) in changed.reversed() {
                    guard let secret else { continue }
                    do { try passwordStore.write(id: profile.id, password: secret, name: profile.name, endpoint: profile.endpoint) }
                    catch { failed.append(profile.endpoint) }
                }
                if !failed.isEmpty {
                    revokeAuthentication(for: ids)
                    throw MutyError("Deletion failed; profiles were kept. Could not restore passwords for: " + failed.joined(separator: ", "))
                }
                throw failure
            }
            revokeAuthentication(for: ids)
            profiles = updated; emptyFolders = keptFolders
            folderColors = keptColors
            folderIcons = keptIcons
            if selectedProfile.map(ids.contains) == true { selectedProfile = nil }
            if inSelectedFolder(selectedFolder) { selectedFolder = nil }
            operationStatus = "Deleted \(affected.count) sessions and \(removedFolders.count) folders."
        } catch { errorMessage = error.localizedDescription }
    }

    func delete(_ p: SessionProfile) {
        deletingSessionItems = true
        defer { deletingSessionItems = false }
        let dependent = profiles.filter { $0.jumpHostID == p.id }
        guard dependent.isEmpty else {
            errorMessage = "This jump host is used by: " + dependent.map(\.name).joined(separator: ", ") + ". Change Connect via in these sessions first."
            return
        }
        guard !readOnly, confirm("Delete “\(p.name)”?", text: "The profile and its saved password will be deleted.") else { return }
        let active = tabs.filter { $0.profile.id == p.id && $0.running }
        let closeActive = !active.isEmpty && confirm("Close Active Connections?", text: "You can leave active connections open after deleting the profile.", action: "Close", cancel: "Keep Open")
        do {
            if !vault.needsSetup { try preparePasswordStorage() }
            let secret = try passwordStore.read(id: p.id)
            try passwordStore.delete(id: p.id)
            let updated = profiles.filter { $0.id != p.id }
            do { try saveCatalog(updated, folders: emptyFolders) }
            catch {
                do {
                    if let secret { try passwordStore.write(id: p.id, password: secret, name: p.name, endpoint: p.endpoint) }
                } catch {
                    revokeAuthentication(for: [p.id])
                    throw MutyError("Profile deletion and password storage rollback failed. The profile was kept; restore the password for item \(p.id).")
                }
                throw error
            }
            revokeAuthentication(for: [p.id])
            profiles = updated
            if selectedProfile == p.id { selectedProfile = nil }
            if closeActive { active.forEach { $0.disconnect() } }
        } catch { errorMessage = error.localizedDescription }
    }

    func reportCleanupError(_ message: String) {
        if shutdownErrors != nil {
            if shutdownErrors?.contains(message) == false { shutdownErrors?.append(message) }
        } else {
            errorMessage = message
        }
    }

    func shutdown(completion: @escaping ([String]) -> Void) {
        reconnectMonitor?.cancel()
        reconnectMonitor = nil
        interruptedTabs.removeAll()
        shutdownErrors = []
        reconnectingTabs.removeAll()
        let connections = tabs
        connections.forEach { $0.disconnect() }
        vault.lock()
        SSHConnection.cleanup.notify(queue: .main) { [self] in
            let errors = shutdownErrors ?? []
            shutdownErrors = nil
            completion(errors)
        }
    }

    func confirm(_ title: String, text: String, action: String = "Continue", cancel: String = "Cancel") -> Bool {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = text
        alert.addButton(withTitle: action); alert.addButton(withTitle: cancel)
        return alert.runWithoutAnimation() == .alertFirstButtonReturn
    }
}
