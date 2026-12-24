import Foundation

struct ConfigurationBackup: Codable, Identifiable {
    let id = UUID()
    var format = "muty.sessions"
    var version = 1
    var sessions: [PortableSession]
    var folders: [String]
    var folderColors: [String: String] = [:]
    var folderIcons: [String: String] = [:]
    struct TreeLayout: Codable {
        let manual: Bool
        let order: [String: [String]]
    }
    var treeLayout: TreeLayout?
    var buttonBar: ButtonBarDocument? = nil
    var restoredSettings: BackupSettings?
    var restoredHighlights: BackupHighlights?
    // Transient credentials: never encoded by configuration-only export.
    var restoredKeys: [BackupKey] = []
    var restoredBookmarks: [String: [SFTPBookmark]] = [:]
    var sourcePath: String? = nil
    var restoredPasswords: [UUID: String] = [:]
    var restoredCredentials: [SavedCredential] = []
    private enum CodingKeys: String, CodingKey { case format, version, sessions, folders, folderColors, folderIcons, treeLayout, buttonBar }
    init(sessions: [PortableSession], folders: [String], folderColors: [String: String] = [:],
         folderIcons: [String: String] = [:], buttonBar: ButtonBarDocument? = nil) {
        self.sessions = sessions
        self.folders = folders
        self.folderColors = folderColors
        self.folderIcons = folderIcons
        self.buttonBar = buttonBar
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        version = try values.decode(Int.self, forKey: .version)
        sessions = try values.decode([PortableSession].self, forKey: .sessions)
        folders = try values.decode([String].self, forKey: .folders)
        folderColors = try values.decodeIfPresent([String: String].self, forKey: .folderColors) ?? [:]
        folderIcons = try values.decodeIfPresent([String: String].self, forKey: .folderIcons) ?? [:]
        treeLayout = try values.decodeIfPresent(TreeLayout.self, forKey: .treeLayout)
        buttonBar = try values.decodeIfPresent(ButtonBarDocument.self, forKey: .buttonBar)
    }
    func validated() throws -> Self {
        guard sessions.count <= 10_000 else { throw MutyError("Backup exceeds 10,000 sessions.") }
        guard format == "muty.sessions", version == 1,
              Set(sessions.map(\.id)).count == sessions.count else {
            throw MutyError("Invalid or unsupported muty backup.")
        }
        if let buttonBar { _ = try buttonBar.validated() }
        return self
    }
    static func read(_ url: URL) throws -> Self {
        try BackupArchive.decode(ProtectedStorage.load(url))
    }
}

// Explicit allowlist: never encode SessionProfile's password flags, key UUID or identity path.
struct PortableSession: Codable, Identifiable {
    var id: UUID
    var name: String
    var description: String?
    var sshEnabled: Bool?
    var sftpEnabled: Bool?
    var host: String
    var port: Int
    var user: String
    var folder: String?
    var favorite: Bool
    var color: String?
    var icon: String?
    var terminalTheme: String?
    var buttonBarSet: String?
    var sftpLocalPath: String?
    var filesLeftPath: String?
    var filesRightPath: String?
    var filesShowHidden: Bool?
    var connectionType: ConnectionType
    var authentication: AuthenticationMode
    var forwards: [PortForward]
    var allowLegacySHA1: Bool?
    var x11Forwarding: Bool?
    var tunnelOnly: Bool?
    var jumpHostID: UUID?
    var keyName: String?
    var keyFingerprint: String?
    var credentialID: UUID? = nil

    init(_ p: SessionProfile, keyName: String?, keyFingerprint: String?, includeCredentialLink: Bool = false) {
        sftpLocalPath = p.sftpLocalPath
        terminalTheme = p.terminalTheme
        buttonBarSet = p.buttonBarSet
        credentialID = includeCredentialLink ? p.credentialID : nil
        description = p.description.isEmpty ? nil : p.description
        sshEnabled = p.sshEnabled; sftpEnabled = p.sftpEnabled
        id = p.id; name = p.name; host = p.host; port = p.port; user = p.user
        filesLeftPath = p.filesLeftPath; filesRightPath = p.filesRightPath; filesShowHidden = p.filesShowHidden
        folder = p.folder; favorite = p.favorite; color = p.color; connectionType = p.connectionType
        icon = p.icon
        allowLegacySHA1 = p.allowLegacySHA1
        x11Forwarding = p.x11Forwarding
        authentication = p.authentication; forwards = p.forwards; tunnelOnly = p.tunnelOnly
        jumpHostID = p.jumpHostID; self.keyName = keyName; self.keyFingerprint = keyFingerprint
    }
    func profile(keyID: UUID?) throws -> SessionProfile {
        if connectionType.usesSSH && authentication.supportsKey && keyID == nil {
            throw MutyError("Select an SSH key or exclude this session.")
        }
        var p = SessionProfile()
        p.sftpLocalPath = sftpLocalPath
        p.terminalTheme = terminalTheme
        p.buttonBarSet = buttonBarSet
        p.description = description ?? ""
        p.sshEnabled = sshEnabled ?? true; p.sftpEnabled = sftpEnabled ?? true
        p.id = id; p.name = name; p.host = host; p.port = port; p.user = user
        p.filesLeftPath = filesLeftPath; p.filesRightPath = filesRightPath; p.filesShowHidden = filesShowHidden
        p.folder = folder; p.favorite = favorite; p.color = color; p.connectionType = connectionType
        p.icon = icon
        p.allowLegacySHA1 = allowLegacySHA1 ?? true
        p.x11Forwarding = x11Forwarding ?? false
        p.authentication = authentication; p.forwards = forwards; p.tunnelOnly = tunnelOnly ?? false
        p.credentialID = credentialID
        p.jumpHostID = jumpHostID; p.keyID = keyID; p.savePassword = false
        return try p.validated()
    }
}

struct RestoreOptions {
    var restoreSessions = true
    var restorePasswords = false
    var replacePasswords = false
    var linkExistingCredentials = false
    var restoreButtonBar = false
    var restoreKeys = false
    var restoreBookmarks = false
    var restoreSettings = false
    var restoreHighlights = false

    struct Selection {
        let ids: Set<UUID>
        let sessions: [PortableSession]
        let allSessions: Bool
        let credentials: [SavedCredential]
        let keys: [BackupKey]
        let hasSecrets: Bool
    }

    func selection(in backup: ConfigurationBackup, requested: Set<UUID>, existing: [SessionProfile],
                   bindings: [UUID: UUID], newKeys: [BackupKey]) -> Selection {
        // Independent categories may refer to matching local profiles, but must never create sessions.
        let selected: Set<UUID>
        if restoreSessions {
            selected = requested
        } else {
            selected = ConfigurationImportPlan(backup: backup, existing: existing, selected: Set(backup.sessions.map(\.id)),
                                               keyBindings: [:], availableKeys: []).existingIDs
        }
        let selectedSessions = backup.sessions.filter { selected.contains($0.id) }
        let referenced = Set(selectedSessions.compactMap(\.credentialID))
        let restoreAll = restoreSessions && backup.sessions.allSatisfy { selected.contains($0.id) }
        let includeUnlinked = restoreAll || !restoreSessions
        let incomingCredentials = backup.restoredCredentials.filter { includeUnlinked || referenced.contains($0.id) }
        let selectedKeyIDs = Set(selectedSessions.compactMap { entry in
            entry.connectionType.usesSSH && entry.authentication.supportsKey ? bindings[entry.id] : nil
        })
        let additions = restoreKeys ? newKeys.filter { key in
            includeUnlinked || selectedKeyIDs.contains(key.id)
        } : []
        let hasSecrets = restorePasswords && (additions.contains { $0.passphrase != nil } || !incomingCredentials.isEmpty ||
            selectedSessions.contains { backup.restoredPasswords[$0.id] != nil })
        return Selection(ids: selected, sessions: selectedSessions, allSessions: restoreAll,
                         credentials: incomingCredentials, keys: additions, hasSecrets: hasSecrets)
    }
}

struct ConfigurationImportPlan {
    var profiles: [SessionProfile] = []
    var notes: [UUID: String] = [:]
    var existingIDs = Set<UUID>()
    var sessionMapping: [UUID: UUID] = [:]

    init(backup: ConfigurationBackup, existing: [SessionProfile], selected: Set<UUID>, keyBindings: [UUID: UUID], availableKeys: Set<UUID>) {
        func matchesJumpRoute(_ entry: PortableSession, _ profile: SessionProfile) -> Bool {
            switch (entry.jumpHostID, profile.jumpHostID) {
            case (nil, nil):
                return true
            case let (incomingID?, currentID?):
                guard let incoming = backup.sessions.first(where: { $0.id == incomingID }),
                      let current = existing.first(where: { $0.id == currentID }),
                      incoming.connectionType.usesSSH, current.connectionType.usesSSH,
                      incoming.jumpHostID == nil, current.jumpHostID == nil else { return false }
                return incoming.host == current.host && incoming.port == current.port && incoming.user == current.user
            default:
                return false
            }
        }

        var mapping: [UUID: UUID] = [:]
        var candidates: [UUID: SessionProfile] = [:]
        for entry in backup.sessions where selected.contains(entry.id) {
            let match = existing.first { $0.id == entry.id } ?? existing.first {
                $0.name == entry.name && $0.folder == SessionProfile.canonicalFolder(entry.folder)
            }
            if let match {
                if match.host == entry.host && match.user == entry.user && match.port == entry.port && match.connectionType == entry.connectionType {
                    guard matchesJumpRoute(entry, match) else {
                        notes[entry.id] = "Conflict with existing session — jump host route differs"
                        continue
                    }
                    mapping[entry.id] = match.id; existingIDs.insert(entry.id)
                    notes[entry.id] = "Already exists — kept unchanged"
                } else { notes[entry.id] = "Conflict with existing session — skipped" }
                continue
            }
            do {
                let key = keyBindings[entry.id].flatMap { availableKeys.contains($0) ? $0 : nil }
                let p = try entry.profile(keyID: key)
                candidates[entry.id] = p; mapping[entry.id] = p.id
            } catch { notes[entry.id] = error.localizedDescription }
        }
        // Remove invalid dependencies transitively; never point a dependent at the wrong host.
        var changed = true
        while changed {
            changed = false
            for (id, p) in Array(candidates) {
                guard let originalJump = p.jumpHostID else { continue }
                guard let mapped = mapping[originalJump],
                      let jump = existing.first(where: { $0.id == mapped }) ?? candidates[originalJump],
                      jump.connectionType == .ssh, jump.jumpHostID == nil, jump.id != id else {
                    candidates.removeValue(forKey: id); mapping.removeValue(forKey: id)
                    notes[id] = "Jump host unavailable or nested — include/fix the jump host first"
                    changed = true; continue
                }
            }
        }
        sessionMapping = mapping
        profiles = backup.sessions.compactMap { entry in
            guard var p = candidates[entry.id] else { return nil }
            if let jump = p.jumpHostID { p.jumpHostID = mapping[jump] }
            return p
        }
    }
}

extension ConfigurationBackup {
    func newKeys(in library: [SSHKeyRecord]) -> [BackupKey] {
        let existing = Set(library.filter { $0.pendingDeletion != true }.map(\.fingerprint))
        return restoredKeys.filter { key in
            guard let fingerprint = key.fingerprint else { return true }
            return !existing.contains(fingerprint)
        }
    }
}
