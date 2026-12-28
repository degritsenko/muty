import AppKit
import SwiftUI
import Combine
import Observation
import SwiftTerm
import Darwin
import os

@MainActor
@Observable
final class SSHConnection: NSObject, Identifiable {
    nonisolated static let cleanup = DispatchGroup()
    let id = UUID()
    @ObservationIgnored private(set) var transferQueue: SFTPTransferQueue?
    var profile: SessionProfile
    private(set) var connectedJumpProfile: SessionProfile?
    @ObservationIgnored var resolveJumpProfile: ((UUID) throws -> SessionProfile)?
    @ObservationIgnored var onSaveJumpPassword: ((SessionProfile, String) throws -> Void)?
    @ObservationIgnored var onSavePassword: ((String) throws -> Void)?
    @ObservationIgnored var onLogError: ((String) -> Void)?
    var tabName: String?
    var buttonBarSelection: ButtonBarSelection?
    let manual: Bool
    let temporary: Bool
    let shellDirectory: String?
    private let deferredStart: Bool
    @ObservationIgnored private(set) var ignoreSavedPassword: Bool
    @ObservationIgnored var onSaveKeyPassphrase: ((UUID, String) throws -> Void)?
    @ObservationIgnored private var pendingKeyPassphrases: [UUID: String] = [:]
    @ObservationIgnored private var pendingTargetPassword: (() throws -> Void)?
    @ObservationIgnored private var pendingJumpPassword: (() throws -> Void)?
    var showingSFTP = false { didSet { if !showingSFTP { restoreSFTPOnReady = false; onTerminalShown?() } } }
    private(set) var fileBrowser: SFTPBrowserModel?
    var hasActiveFilesOperation: Bool {
        profile.connectionType == .files && (fileBrowser?.copyingFiles == true || fileBrowser?.removing == true || fileBrowser?.transferQueue.running == true)
    }
    private(set) var activeTunnels: ActiveTunnelManager?
    @ObservationIgnored var initialTunnelStartOverrides: [UUID: Bool] = [:]

    func tunnelStartOverrides(for rules: [PortForward]) -> [UUID: Bool] {
        if let activeTunnels { return activeTunnels.reconnectOverrides(for: rules) }
        let unchangedIDs = Set(rules.filter { rule in profile.forwards.contains(rule) }.map(\.id))
        return initialTunnelStartOverrides.filter { unchangedIDs.contains($0.key) }
    }

    private(set) var canOpenSFTP = false { didSet { if canOpenSFTP { onSFTPReady?() } } }
    @ObservationIgnored private var nativeDriver: LibSSHDriver?
    private(set) var serverSoftware: String?
    private(set) var authenticationMethod: String?
    private(set) var negotiatedMAC: String?
    private(set) var negotiatedKex: String?
    private(set) var sshRTTMilliseconds: Int?
    private(set) var tcpTraffic: (rx: UInt64, tx: UInt64)?
    @ObservationIgnored private var wakeObserver: AnyCancellable?
    @ObservationIgnored var onTransportFailure: (() -> Void)?
    var transportReady: Bool { connectedAt != nil && nativeDriver != nil }
    private(set) var connectedAt: ContinuousClock.Instant?
    private(set) var status = "Not Started"
    private(set) var x11Warning: String?
    private(set) var negotiatedCipher: String?
    private(set) var running = false
    private(set) var error: String?
    private(set) var remoteTitle: String?
    var hasUnreadOutput = false
    @ObservationIgnored var hasDisplayedTerminal = false
    @ObservationIgnored var onTerminalOutput: (() -> Void)?
    @ObservationIgnored var restoreSFTPOnReady = false
    @ObservationIgnored var onSFTPReady: (() -> Void)?
    @ObservationIgnored var onTerminalShown: (() -> Void)?
    private(set) var isLogging = false
    private(set) var logURL: URL?
    @ObservationIgnored private var outputLog: SessionOutputLog?
    private(set) var finishingLog = false
    @ObservationIgnored var onLogNotice: ((String, URL?) -> Void)?
    @ObservationIgnored private var lastLogOutput = ContinuousClock.now
    @ObservationIgnored private var logDrain: Task<Void, Never>?

    let terminal = ReconnectTerminalView(frame: .zero)
    @ObservationIgnored private var started = false
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var disconnectCleanupPending = false
    @ObservationIgnored private var disconnectTask: Task<Void, Never>?
    private let disconnectCompletion = DispatchGroup()
    @ObservationIgnored private var authenticationGeneration = UUID()
    @ObservationIgnored private var childPID: pid_t = 0
    @ObservationIgnored var keyLibrary: SSHKeyLibrary?
    private let credentials: any CredentialStore
    private let knownHostsFile: URL

    init(profile: SessionProfile, manual: Bool, temporary: Bool = false,
         credentials: any CredentialStore, knownHostsFile: URL = SSHNetworking.knownHostsFile, deferredStart: Bool = false, ignoreSavedPassword: Bool = false, transferQueue: SFTPTransferQueue? = nil,
         shellDirectory: String? = nil) {
        self.shellDirectory = shellDirectory
        self.transferQueue = transferQueue
        self.credentials = credentials
        self.knownHostsFile = knownHostsFile
        self.profile = profile; self.manual = manual; self.temporary = temporary
        self.deferredStart = deferredStart
        self.ignoreSavedPassword = ignoreSavedPassword
        super.init()
        if deferredStart { status = "Restored" }
        terminal.terminalDelegate = terminal
        terminal.onTitle = { [weak self] in self?.remoteTitle = $0 }
        terminal.onExit = { [weak self] in self?.didTerminate(exitCode: $0) }
        terminal.configureScrollBar()
        terminal.highlightsAllSearchMatches = true
        terminal.searchMatchBackgroundColor = NSColor(srgbRed: 0.53, green: 0.81, blue: 1, alpha: 1)
        terminal.searchMatchForegroundColor = .black
        terminal.onOutput = { [weak self] data in
            guard let self, !data.isEmpty else { return }
            guard let log = self.outputLog else { return }
            self.lastLogOutput = .now
            let terminal = self.terminal.terminalDimensions
            do { try log.write(data, columns: terminal.cols, rows: terminal.rows) }
            catch { self.stopLogging(reason: error.localizedDescription) }
        }
        terminal.onVisibleOutput = { [weak self] in self?.onTerminalOutput?() }
        // Avoid SwiftTerm's implicit link regex on the main thread.
        terminal.linkReporting = .explicit
        terminal.linkHighlightMode = .alwaysWithModifier
        terminal.optionAsMetaKey = UserDefaults.standard.object(forKey: "optionAsMetaKey") as? Bool ?? true
        applyColorScheme(TerminalColorScheme.resolve(profile.terminalTheme ?? UserDefaults.standard.string(forKey: "terminalTheme") ?? TerminalColorScheme.mutyDark.rawValue))
        terminal.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    }

    static func localShellHostName() -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN))
        guard gethostname(&buffer, buffer.count) == 0 else { return "Local Shell" }
        let hostname = String(cString: buffer).components(separatedBy: ".").first ?? ""
        return hostname.isEmpty ? "Local Shell" : hostname
    }

    func start() {
        guard !started, !stopping, !deferredStart, profile.connectionType != .files else { return }
        started = true
        do {
            var p = try profile.validated()
            profile = p
            if p.connectionType == .localShell {
                if tabName == nil && profile.name == "Local Shell" { tabName = Self.localShellHostName() }
                try startLocalShell()
                return
            }
            if p.authentication.supportsKey, p.keyID == nil, keyLibrary != nil {
                throw MutyError("Select or import an SSH key in Session Settings.")
            }
            if p.authentication.supportsKey, let keyID = p.keyID {
                guard let keyLibrary else { throw MutyError("SSH key library unavailable.") }
                p.identityFile = try keyLibrary.path(for: keyID)
            }
            try SSHHostKeyStore.prepare(file: knownHostsFile)
            var resolvedJump: SessionProfile?
            if let jumpID = p.jumpHostID {
                guard let resolveJumpProfile else { throw MutyError("Jump host is unavailable.") }
                var jump = try resolveJumpProfile(jumpID).validated()
                guard jump.connectionType == .ssh, jump.id != p.id, jump.jumpHostID == nil else {
                    throw MutyError("Select one SSH jump host without another jump host.")
                }
                connectedJumpProfile = jump
                if jump.authentication.supportsKey, jump.keyID == nil, keyLibrary != nil {
                    throw MutyError("Select or import an SSH key for the jump host.")
                }
                if jump.authentication.supportsKey, let keyID = jump.keyID {
                    guard let keyLibrary else { throw MutyError("SSH key library unavailable.") }
                    jump.identityFile = try keyLibrary.path(for: keyID)
                }
                resolvedJump = jump
            }
            guard PortForward.validHost(p.host), resolvedJump.map({ PortForward.validHost($0.host) }) ?? true else {
                throw MutyError("Unsupported SSH host name.")
            }
            try SSHHostKeyStore.validate(file: knownHostsFile)
            try startNative(p, jump: resolvedJump)
        } catch {
            discardPendingPasswords()
            releaseTransport()
            self.error = error.localizedDescription; status = "Start Failed"; running = false
        }
    }

    @ObservationIgnored private weak var interactivePanel: NativeSSHInteractivePanel?

    private func nativePrompt(_ node: SessionProfile, jump: Bool) -> LibSSHDriver.Ask {
        let generation = authenticationGeneration
        return { [weak self] challenge in
            guard let self, !self.stopping, self.authenticationGeneration == generation else { return nil }
            switch challenge {
            case .trust(let fingerprint):
                let alert = NSAlert()
                alert.messageText = "Trust Server Key?"
                alert.informativeText = "Verify the server fingerprint before trusting this host.\n\n" + fingerprint
                alert.addButton(withTitle: "Trust and Connect")
                alert.addButton(withTitle: "Cancel")
                guard alert.runWithoutAnimation() == .alertFirstButtonReturn, !self.stopping,
                      self.authenticationGeneration == generation else { return nil }
                return ["yes"]
            case .passphrase(let rejected):
                if let id = node.keyID { self.pendingKeyPassphrases[id] = nil }
                if !rejected, let keyID = node.keyID,
                   let id = self.keyLibrary?.keys.first(where: { $0.id == keyID })?.passphraseID,
                   let stored = try self.credentials.read(id: id) { return [stored] }
                let panel = NativeSSHPasswordPanel(endpoint: node.endpoint, prompt: "Passphrase:",
                    canSave: node.keyID != nil && self.onSaveKeyPassphrase != nil, replaceSaved: false, passphrase: true)
                defer { panel.clearSecrets() }
                guard panel.run() == .OK, !self.stopping, generation == self.authenticationGeneration,
                      let (secret, remember) = panel.result else { return nil }
                if remember, let id = node.keyID { self.pendingKeyPassphrases[id] = secret }
                return [secret]
            case .password(let rejected):
                if jump { self.pendingJumpPassword = nil } else { self.pendingTargetPassword = nil }
                let saved = node.savePassword || node.credentialID != nil
                if !rejected, !self.ignoreSavedPassword, saved,
                   let value = try self.credentials.read(id: node.credentialID ?? node.id) { return [value] }
                let save: ((String) -> Void)?
                if jump {
                    save = self.onSaveJumpPassword.map { action in
                        { [weak self] secret in self?.pendingJumpPassword = { try action(node, secret) } }
                    }
                } else {
                    save = self.onSavePassword.map { action in
                        { [weak self] secret in self?.pendingTargetPassword = { try action(secret) } }
                    }
                }
                return self.promptForSecret("Password:", allowSave: true, endpoint: node.endpoint,
                    save: save, canSave: jump || !self.temporary, replaceSaved: node.savePassword && (rejected || self.ignoreSavedPassword),
                    passwordRejected: rejected).map { [$0] }
            case .interactive(let instructions, let prompts):
                if jump { self.pendingJumpPassword = nil } else { self.pendingTargetPassword = nil }
                let panel = NativeSSHInteractivePanel(endpoint: node.endpoint, instructions: instructions, prompts: prompts)
                self.interactivePanel = panel
                defer { panel.clearSecrets(); self.interactivePanel = nil }
                guard panel.run() == .OK, !self.stopping, generation == self.authenticationGeneration else { return nil }
                return panel.answers
            }
        }
    }

    private func startNative(_ node: SessionProfile, jump: SessionProfile?) throws {
        let generation = authenticationGeneration
        x11Warning = nil
        let driver = try LibSSHDriver(profile: node, hosts: knownHostsFile,
            expectedFingerprint: keyLibrary?.expectedFingerprint(for: node.keyID), ask: nativePrompt(node, jump: false), notify: { [weak self] event in
            guard let self, self.nativeDriver != nil else { return }
            switch event {
            case .x11Unavailable(let reason):
                guard !self.stopping, self.authenticationGeneration == generation else { return }
                self.x11Warning = reason
            case .jumpAuthenticated(let usedPassword):
                guard !self.stopping, self.authenticationGeneration == generation else { return }
                if usedPassword, let action = self.pendingJumpPassword {
                    self.pendingJumpPassword = nil
                    do { try action() } catch { self.error = "Jump-host password was not saved: " + error.localizedDescription }
                }
            case .ready(let cipher, let mac, let kex, let server, let authentication):
                guard !self.stopping, self.authenticationGeneration == generation else { return }
                self.connectedAt = .now
                self.negotiatedCipher = cipher
                self.serverSoftware = server
                self.authenticationMethod = authentication.method
                self.negotiatedMAC = mac
                self.negotiatedKex = kex
                if let driver = self.nativeDriver {
                    if node.sshEnabled && !node.tunnelOnly { self.terminal.attachNative(driver) }
                    self.activeTunnels = ActiveTunnelManager(driver: driver, rules: node.forwards, reconnectOverrides: self.initialTunnelStartOverrides)
                    self.activeTunnels?.startConfigured()
                }
                self.status = "Connected"
                self.commitAuthenticatedPasswords(nativePassword: authentication.usedPassword)
                self.canOpenSFTP = node.sftpEnabled && !node.tunnelOnly
            case .output(let bytes, let driver):
                self.terminal.receiveOutput(bytes[...], driver: driver)
            case .roundTrip(let milliseconds):
                self.sshRTTMilliseconds = milliseconds
            case .traffic(let rx, let tx):
                self.tcpTraffic = (rx, tx)
            case .ended(let reason):
                guard !self.stopping else { return }
                let wasConnected = self.transportReady
                self.drainLogAfterExit()
                self.disconnect()
                if let reason {
                    self.error = reason
                    if wasConnected { self.onTransportFailure?() }
                    self.terminal.feedOutput(Array(("\r\n" + reason + "\r\n").utf8)[...])
                }
            }
        })
        if let jump { try driver.via(jump, expectedFingerprint: keyLibrary?.expectedFingerprint(for: jump.keyID), ask: nativePrompt(jump, jump: true)) }
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak driver] _ in driver?.didWake() }
        nativeDriver = driver
        status = "Connecting"
        running = true
        let screen = terminal.terminalDimensions
        driver.start(cols: screen.cols, rows: screen.rows)
    }

    private func browserQueue() -> SFTPTransferQueue {
        // The jump profile can change between scheduling a reconnect and connecting.
        let jump = connectedJumpProfile?.endpoint
        if let transferQueue, transferQueue.jumpEndpoint == jump { return transferQueue }
        let queue = SFTPTransferQueue(jumpEndpoint: jump)
        transferQueue = queue
        return queue
    }

    func openFileBrowser(app: AppModel, initialDirectories: (left: String, right: String)? = nil, present: Bool = true) {
        guard profile.connectionType != .localShell else { return }
        if profile.connectionType == .files {
            if fileBrowser == nil {
                let queue = browserQueue()
                let stateID = temporary ? profile.id : queue.id
                func initialPath(_ path: String?) -> String? {
                    guard let path else { return nil }
                    let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
                    var directory: ObjCBool = false
                    return expanded.hasPrefix("/") && FileManager.default.fileExists(atPath: expanded, isDirectory: &directory)
                        && directory.boolValue ? expanded : nil
                }
                queue.localPath = queue.localPath ?? initialPath(profile.filesLeftPath)
                queue.remotePath = queue.remotePath ?? initialPath(profile.filesRightPath)
                if let initialDirectories {
                    queue.localPath = initialDirectories.left
                    if !initialDirectories.right.isEmpty { queue.remotePath = initialDirectories.right }
                }
                fileBrowser = SFTPBrowserModel(localOnly: true, client: SFTPClient(localFilesystem: true, arguments: []),
                                              app: app, sessionID: stateID, transferQueue: queue, endpoint: "Local Files", temporary: temporary,
                                              filesProfileID: temporary ? nil : profile.id, filesShowHidden: profile.filesShowHidden)
            }
            showingSFTP = true
            terminal.cancelPendingPaste()
            if app.selectedTab == id { terminal.window?.makeFirstResponder(nil) }
            fileBrowser?.start()
            return
        }
        guard profile.connectionType == .ssh, profile.sftpEnabled, !profile.tunnelOnly,
              running, transportReady else {
            showingSFTP = false
            app.errorMessage = "Wait for SSH authentication to finish, or reconnect first."
            return
        }
        if fileBrowser == nil {
            fileBrowser = makeSFTPBrowser(app: app)
        }
        if present {
            showingSFTP = true
            terminal.cancelPendingPaste()
            if app.selectedTab == id { terminal.window?.makeFirstResponder(nil) }
        }
        fileBrowser?.start()
    }

    func makeSFTPBrowser(app: AppModel) -> SFTPBrowserModel? {
        guard canOpenSFTP, running, transportReady else { return nil }
        let queue = browserQueue()
        queue.remotePath = "."
        let sudoReadyMarker = "MUTY_SFTP_READY_" + UUID().uuidString
        func sudoScript(pty: Bool) -> String {
            let raw = pty ? "stty raw -echo || exit 1; " : ""
            let server = raw + "printf '%s' " + SSHNetworking.quote(sudoReadyMarker) + "; exec \"$1\" 2>/dev/null"
            return raw + "for p in /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server /usr/lib/ssh/sftp-server /usr/lib/sftp-server; do if test -x \"$p\"; then exec env LC_ALL=C sudo -S -p 'MUTY_SUDO_PASSWORD:' -- sh -c " + SSHNetworking.quote(server) + " muty-sftp \"$p\"; fi; done; printf 'External sftp-server not found' >&2; exit 1"
        }
        return SFTPBrowserModel(sudoArguments: profile.user == "root" ? nil : [sudoScript(pty: false)],
                                      sudoPTYArguments: profile.user == "root" ? nil : [sudoScript(pty: true)],
                                      sudoReadyMarker: sudoReadyMarker, loginIsRoot: profile.user == "root",
                                      client: SFTPClient(arguments: [], driver: nativeDriver), app: app, sessionID: profile.id,
                                      transferQueue: queue, endpoint: profile.endpoint, sftpLocalPath: profile.sftpLocalPath,
                                      jumpEndpoint: connectedJumpProfile?.endpoint, temporary: temporary)
    }

    private func releaseTransport() {
        connectedAt = nil
        canOpenSFTP = false
        if let driver = nativeDriver {
            activeTunnels?.connectionEnded()
            terminal.detachNative()
            nativeDriver = nil
            serverSoftware = nil
            authenticationMethod = nil
            negotiatedMAC = nil
            negotiatedKex = nil
            wakeObserver = nil
            sshRTTMilliseconds = nil
            tcpTraffic = nil
            let completion = disconnectCompletion
            completion.enter()
            Self.cleanup.enter()
            driver.stop { completion.leave(); SSHConnection.cleanup.leave() }
        }
    }

    private func promptForSecret(_ prompt: String, allowSave: Bool, endpoint: String,
                                 save saveAction: ((String) -> Void)?, canSave: Bool, replaceSaved: Bool,
                                 passwordRejected: Bool) -> String? {
        let generation = authenticationGeneration
        let panel = NativeSSHPasswordPanel(endpoint: endpoint, prompt: allowSave ? "Password:" : prompt,
                                           canSave: allowSave && canSave && saveAction != nil, replaceSaved: replaceSaved,
                                           passwordRejected: passwordRejected)
        defer { panel.clearSecrets() }
        guard panel.run() == .OK, !stopping, generation == authenticationGeneration,
              let (secret, remember) = panel.result else { return nil }
        if remember { saveAction?(secret) }
        return secret
    }

    private func commitAuthenticatedPasswords(nativePassword: Bool = false) {
        if transportReady {
            let pending = pendingKeyPassphrases
            pendingKeyPassphrases.removeAll()
            for (id, secret) in pending {
                do { try onSaveKeyPassphrase?(id, secret) }
                catch { self.error = "Key passphrase was not saved: " + error.localizedDescription }
            }
        }
        if nativePassword, let action = pendingTargetPassword {
            pendingTargetPassword = nil
            do { try action(); ignoreSavedPassword = false }
            catch { self.error = "Password was not saved: " + error.localizedDescription }
        }
    }
    private func discardPendingPasswords() {
        interactivePanel?.finish(.cancel)
        pendingKeyPassphrases.removeAll()
        pendingTargetPassword = nil; pendingJumpPassword = nil
    }

    private func startLocalShell() throws {
        let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? "/bin/zsh"
        guard shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else {
            throw MutyError("Your default shell is not executable: \(shell)")
        }
        let workingDirectory = shellDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &isDirectory),
              isDirectory.boolValue, Darwin.access(workingDirectory, R_OK | X_OK) == 0 else {
            throw MutyError("Working directory is unavailable or inaccessible: \(workingDirectory)")
        }
        var env = ProcessInfo.processInfo.environment
        for key in Array(env.keys) where key.hasPrefix("MUTY_ASKPASS_") || key.hasPrefix("SSH_ASKPASS") {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"; env["COLORTERM"] = "truecolor"
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        env["USER"] = NSUserName(); env["LOGNAME"] = NSUserName(); env["SHELL"] = shell
        env["PATH"] = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PWD"] = workingDirectory
        childPID = try terminal.startShell(shell, environment: env.map { "\($0.key)=\($0.value)" },
                                           directory: workingDirectory)
        running = true; status = "Shell Running"
    }

    func revokeAuthentication() {
        authenticationReusable = false
        authenticationGeneration = UUID()
        discardPendingPasswords()
        if profile.connectionType == .ssh && !transportReady {
            disconnect()
            status = "Settings Changed"
            return
        }
        if !started { stopping = true; status = "Settings Changed"; releaseTransport() }
    }

    private func isForegroundSSH(_ group: pid_t) -> Bool {
        var name = [CChar](repeating: 0, count: 64)
        guard proc_name(group, &name, UInt32(name.count)) > 0 else { return false }
        return String(cString: name) == "ssh"
    }

    func disconnect(preservingLocalBrowser: Bool = false) {
        terminal.flushPendingOutput()
        if profile.connectionType != .ssh, !preservingLocalBrowser, let browser = fileBrowser {
            browser.disconnect(preserveCleanupPassword: true)
            fileBrowser = nil
            Self.cleanup.enter()
            Task { await browser.finishForQuit(); Self.cleanup.leave() }
        }
        guard !disconnectCleanupPending else { return }
        stopping = true
        if running { error = nil }
        if logDrain == nil { stopLogging() }
        terminal.cancelPendingPaste()
        canOpenSFTP = false
        let foreground = profile.connectionType == .localShell && running
            ? terminal.foregroundGroup : -1
        // Interactive ssh forwards Ctrl+C to the remote PTY and keeps the local session open.
        if foreground > 0, foreground != childPID, !isForegroundSSH(foreground) {
            // Let the terminal deliver Ctrl+C to the foreground job, including
            // sudo's signal forwarding, before tearing down the shell's PTY.
            disconnectCleanupPending = true
            terminal.send(txt: "\u{3}")
            running = false; status = "Disconnecting"
            Self.cleanup.enter()
            disconnectTask = Task { [self] in
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while case let group = terminal.foregroundGroup, group > 0, group != childPID, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                disconnectCleanupPending = false
                finishDisconnect()
                disconnectTask = nil
                Self.cleanup.leave()
            }
        } else if profile.connectionType == .ssh, let browser = fileBrowser {
            // Retain the connection and its master until staged uploads are removed.
            disconnectCleanupPending = true
            browser.disconnect(preserveCleanupPassword: true)
            running = false
            status = "Disconnecting"
            Self.cleanup.enter()
            disconnectTask = Task { [self] in
                await browser.finishForQuit()
                disconnectCleanupPending = false
                finishDisconnect()
                disconnectTask = nil
                Self.cleanup.leave()
            }
        } else {
            finishDisconnect()
        }
    }

    var disconnectFinished: Bool {
        !disconnectCleanupPending && disconnectCompletion.wait(timeout: .now()) == .success
    }

    func waitForDisconnect() async {
        await disconnectTask?.value
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            disconnectCompletion.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
    }

    private func finishDisconnect() {
        discardPendingPasswords()
        releaseTransport()
        terminal.onTransportInput = nil
        stopChildProcess()
        running = false
        status = profile.connectionType == .localShell ? "Shell Stopped" : "Disconnected"
        negotiatedCipher = nil
    }

    @ObservationIgnored private(set) var authenticationReusable = true

    private func stopChildProcess() {
        let pid = childPID
        guard pid > 0 else { return }
        let ownsGroup = terminal.inputTarget == .process(pid) && getpgid(pid) == pid
        if ownsGroup { _ = kill(-pid, SIGHUP) }
        terminal.stopShell()
        childPID = 0
        // SwiftTerm owns waitpid and escalates on release. Never signal a reaped PID.
        Self.cleanup.enter()
        let completion = disconnectCompletion
        completion.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { Self.cleanup.leave(); completion.leave() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while kill(pid, 0) == 0, ContinuousClock.now < deadline { usleep(20_000) }
        }
    }

    func startLogging() {
        guard running, !isLogging, !finishingLog else { return }
        let panel = NSSavePanel()
        panel.title = "Start Session Logging"
        let name = (tabName ?? profile.name).map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? String($0) : "_" }.joined()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let timestamp = formatter.string(from: Date())
        panel.nameFieldStringValue = String(name.prefix(80)) + "_" + timestamp + ".log"
        panel.message = "Records new terminal output as plain text. Output may contain sensitive information."
        panel.animationBehavior = .none
        guard panel.runModal() == .OK, let url = panel.url, running else { return }
        do { try beginLogging(to: url) }
        catch { onLogError?("Cannot start logging: " + error.localizedDescription) }
    }
    func beginLogging(to url: URL) throws {
        guard running, !isLogging else { throw MutyError("Start a session before enabling logging.") }
        guard !finishingLog else { throw MutyError("The previous session log is still being saved.") }
        let alternate = terminal.terminalInputStateSnapshot()?.isAlternateBuffer == true
        outputLog = try SessionOutputLog(url: url, alternate: alternate) { [weak self] _ in
            DispatchQueue.main.async { self?.stopLogging() }
        }
        logURL = url
        isLogging = true
        onLogNotice?("Logging started · " + url.lastPathComponent, nil)
    }

    // SwiftTerm may still deliver queued bytes after the process exit callback.
    // Wait for a quiet interval, bounded in case a descendant keeps the PTY open.
    private func drainLogAfterExit() {
        guard outputLog != nil, logDrain == nil else { return }
        lastLogOutput = .now
        let deadline = lastLogOutput.advanced(by: .seconds(3))
        let completion = disconnectCompletion
        completion.enter()
        Self.cleanup.enter()
        logDrain = Task { [self] in
            defer { completion.leave(); Self.cleanup.leave() }
            while !Task.isCancelled {
                let until = min(deadline, lastLogOutput.advanced(by: .milliseconds(300)))
                if until <= .now { break }
                do { try await Task.sleep(until: until, clock: .continuous) }
                catch { return }
            }
            if !Task.isCancelled { stopLogging() }
        }
    }

    func stopLogging(reason: String? = nil) {
        guard let log = outputLog else { return }
        logDrain?.cancel()
        logDrain = nil
        let reportError = onLogError
        let notice = onLogNotice
        outputLog = nil
        finishingLog = true
        isLogging = false
        Self.cleanup.enter()
        let completion = disconnectCompletion
        completion.enter()
        log.finish { [weak self] error in
            DispatchQueue.main.async {
                defer { completion.leave(); Self.cleanup.leave() }
                self?.finishingLog = false
                if let failure = error?.localizedDescription ?? reason {
                    reportError?("Logging stopped · " + log.url.lastPathComponent + "\n" + failure)
                } else {
                    let size = ByteCountFormatter.string(fromByteCount: log.byteCount, countStyle: .file)
                    notice?("Log saved · " + log.url.lastPathComponent + " · " + size, log.url)
                }
            }
        }
    }

    func inheritLastLog(from connection: SSHConnection) { logURL = connection.logURL }

    var logTooltip: String {
        guard let log = outputLog else { return finishingLog ? "\nSaving log…" : "" }
        let seconds = max(0, Int(Date().timeIntervalSince(log.started)))
        let duration = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        let size = ByteCountFormatter.string(fromByteCount: log.byteCount, countStyle: .file)
        return "\nRecording · " + log.url.lastPathComponent + "\n" + duration + " · " + size
    }

    func showLogFile() { if let logURL { NSWorkspace.shared.activateFileViewerSelecting([logURL]) } }

    func setFontSize(_ size: Double) {
        let name = UserDefaults.standard.string(forKey: "terminalFontName") ?? ""
        let font = NSFont(name: name, size: CGFloat(size)) ?? .monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
        guard terminal.font != font else { return }
        terminal.font = font
    }

    func setScrollback(_ lines: Int) {
        let bounded = max(1000, min(50000, lines))
        terminal.setHistoryLimit(bounded)
    }

    func setTheme(_ theme: String) {
        applyColorScheme(TerminalColorScheme.resolve(theme))
    }

    private func applyColorScheme(_ scheme: TerminalColorScheme) {
        terminal.nativeBackgroundColor = scheme.background
        terminal.nativeForegroundColor = scheme.foreground
        terminal.installColors(scheme.ansiColors)
    }

    func setOptionAsMeta(_ enabled: Bool) {
        terminal.optionAsMetaKey = enabled
    }

    private func didTerminate(exitCode: Int32?) {
        terminal.flushPendingOutput()
        if disconnectCleanupPending {
            childPID = 0
            return
        }
        negotiatedCipher = nil
        drainLogAfterExit()
        terminal.cancelPendingPaste()
        if !stopping { commitAuthenticatedPasswords() }
        discardPendingPasswords()
        if profile.connectionType == .ssh, fileBrowser != nil {
            childPID = 0
            disconnect()
            return
        }
        releaseTransport()
        running = false; childPID = 0
        guard !stopping else { status = profile.connectionType == .localShell ? "Shell Stopped" : "Disconnected"; return }
        status = profile.connectionType == .localShell ? "Shell Stopped" : "Disconnected"
    }
}
