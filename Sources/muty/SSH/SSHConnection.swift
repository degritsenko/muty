import AppKit
import SwiftUI
import Combine
import Observation
import SwiftTerm
import Darwin

@MainActor
@Observable
final class SSHConnection: NSObject, Identifiable, LocalProcessTerminalViewDelegate {
    nonisolated static let cleanup = DispatchGroup()
    let id = UUID()
    let transferQueueID: UUID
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

    private let startTime = Date()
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
         credentials: any CredentialStore, knownHostsFile: URL = SSHNetworking.knownHostsFile, deferredStart: Bool = false, ignoreSavedPassword: Bool = false, transferQueueID: UUID = UUID(),
         shellDirectory: String? = nil) {
        self.shellDirectory = shellDirectory
        self.transferQueueID = transferQueueID
        self.credentials = credentials
        self.knownHostsFile = knownHostsFile
        self.profile = profile; self.manual = manual; self.temporary = temporary
        self.deferredStart = deferredStart
        self.ignoreSavedPassword = ignoreSavedPassword
        super.init()
        if deferredStart { status = "Restored" }
        terminal.processDelegate = self
        terminal.configureScrollBar()
        terminal.onOutput = { [weak self] data in
            guard let self, !data.isEmpty else { return }
            guard let log = self.outputLog else { return }
            self.lastLogOutput = .now
            let terminal = self.terminal.getTerminal()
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
            if p.authentication.supportsKey, let keyID = p.keyID {
                guard let keyLibrary else { throw MutyError("SSH key library unavailable.") }
                p.identityFile = try keyLibrary.path(for: keyID)
            }
            try KnownHostsStore.prepare(file: knownHostsFile)
            var resolvedJump: SessionProfile?
            if let jumpID = p.jumpHostID {
                guard let resolveJumpProfile else { throw MutyError("Jump host is unavailable.") }
                var jump = try resolveJumpProfile(jumpID).validated()
                guard jump.connectionType == .ssh, jump.id != p.id, jump.jumpHostID == nil else {
                    throw MutyError("Select one SSH jump host without another jump host.")
                }
                connectedJumpProfile = jump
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
                return "yes"
            case .passphrase(let rejected):
                if let id = node.keyID { self.pendingKeyPassphrases[id] = nil }
                if !rejected, let keyID = node.keyID,
                   let id = self.keyLibrary?.keys.first(where: { $0.id == keyID })?.passphraseID,
                   let stored = try self.credentials.read(id: id) { return stored }
                let panel = NativeSSHPasswordPanel(endpoint: node.endpoint, prompt: "Passphrase:",
                    canSave: node.keyID != nil && self.onSaveKeyPassphrase != nil, replaceSaved: false, passphrase: true)
                defer { panel.clearSecrets() }
                guard panel.run() == .OK, !self.stopping, generation == self.authenticationGeneration,
                      let (secret, remember) = panel.result else { return nil }
                if remember, let id = node.keyID { self.pendingKeyPassphrases[id] = secret }
                return secret
            case .password(let rejected):
                if jump { self.pendingJumpPassword = nil } else { self.pendingTargetPassword = nil }
                let saved = node.savePassword || node.credentialID != nil
                if !rejected, !self.ignoreSavedPassword, saved,
                   let value = try self.credentials.read(id: node.credentialID ?? node.id) { return value }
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
                    passwordRejected: rejected)
            }
        }
    }

    private func startNative(_ node: SessionProfile, jump: SessionProfile?) throws {
        let generation = authenticationGeneration
        x11Warning = nil
        let driver = try LibSSHDriver(profile: node, hosts: knownHostsFile, ask: nativePrompt(node, jump: false), notify: { [weak self] event in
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
                self.drainLogAfterExit()
                self.disconnect()
                if let reason {
                    self.error = reason
                    self.terminal.feedOutput(Array(("\r\n" + reason + "\r\n").utf8)[...])
                }
            }
        })
        if let jump { try driver.via(jump, ask: nativePrompt(jump, jump: true)) }
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak driver] _ in driver?.didWake() }
        nativeDriver = driver
        status = "Connecting"
        running = true
        let screen = terminal.getTerminal()
        driver.start(cols: screen.cols, rows: screen.rows)
    }

    func openFileBrowser(app: AppModel, initialDirectories: (left: String, right: String)? = nil, present: Bool = true) {
        guard profile.connectionType != .localShell else { return }
        if profile.connectionType == .files {
            if fileBrowser == nil {
                let stateID = temporary ? profile.id : transferQueueID
                // Keep pane paths and running transfers tab-local, but recover by saved profile.
                let queue = app.transferQueue(for: transferQueueID, profileID: temporary ? nil : profile.id,
                                              endpoint: "Local Files", jump: nil)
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
        let stateID = transferQueueID
        let queue = app.transferQueue(for: stateID, profileID: temporary ? nil : profile.id, endpoint: profile.endpoint, jump: connectedJumpProfile)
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
        running = true; status = "Shell Running"
        terminal.startProcess(executable: shell, args: ["-l"],
                              environment: env.map { "\($0.key)=\($0.value)" },
                              currentDirectory: workingDirectory)
        childPID = terminal.process.shellPid
        guard childPID > 0 else { throw MutyError("Could not start the local shell.") }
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
            ? tcgetpgrp(terminal.process.childfd) : -1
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
                while terminal.process.running, terminal.process.childfd >= 0,
                      tcgetpgrp(terminal.process.childfd) != childPID, ContinuousClock.now < deadline {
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
        let ownsGroup = pid > 0 && getpgid(pid) == pid
        if ownsGroup { _ = kill(-pid, SIGHUP) }
        terminal.terminate()
        childPID = 0
        // Do not reap the leader before killing remaining group members: its PID
        // reserves the group ID while cleanup runs. terminate cancels SwiftTerm's monitor.
        Self.cleanup.enter()
        let completion = disconnectCompletion
        completion.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { Self.cleanup.leave(); completion.leave() }
            usleep(250_000)
            if ownsGroup { _ = kill(-pid, SIGKILL) }
            else { _ = kill(pid, SIGKILL) }
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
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
        let alternate = terminal.getTerminal().isCurrentBufferAlternate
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

    func showFind() {
        let item = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        terminal.performFindPanelAction(item)
    }

    func setFontSize(_ size: Double) {
        let name = UserDefaults.standard.string(forKey: "terminalFontName") ?? ""
        let font = NSFont(name: name, size: CGFloat(size)) ?? .monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
        guard terminal.font != font else { return }
        terminal.font = font
    }

    func setScrollback(_ lines: Int) {
        let bounded = max(1000, min(50000, lines))
        if terminal.getTerminal().options.scrollback != bounded {
            terminal.getTerminal().changeHistorySize(bounded)
        }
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

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        DispatchQueue.main.async { [weak self] in self?.remoteTitle = title }
    }
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in self?.didTerminate(exitCode: exitCode) }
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

final class ReconnectTerminalView: LocalProcessTerminalView {
    private var nativeDelegate: NativeTerminalDelegate?
    enum InputTarget: Equatable { case process(pid_t), native(ObjectIdentifier) }
    var inputTarget: InputTarget? {
        if let nativeDelegate { return .native(ObjectIdentifier(nativeDelegate)) }
        return process.running ? .process(process.shellPid) : nil
    }
    func attachNative(_ driver: LibSSHDriver) {
        cancelPendingPaste()
        nativeDelegate = NativeTerminalDelegate(driver)
        terminalDelegate = nativeDelegate
        driver.resize(cols: getTerminal().cols, rows: getTerminal().rows)
    }
    func detachNative() {
        cancelPendingPaste()
        terminalDelegate = self
        nativeDelegate = nil
    }
    var onTransportInput: ((ArraySlice<UInt8>) -> Void)? { didSet { cancelPendingPaste() } }
    var onConsoleInput: ((String) -> Void)?
    var onConsolePaste: ((String, MultilinePasteOptions) -> Void)?

    func feedOutput(_ bytes: ArraySlice<UInt8>) {
        let reportsMouse = allowMouseReporting
        if getTerminal().mouseMode == .off { allowMouseReporting = false }
        defer { allowMouseReporting = reportsMouse }
        feed(byteArray: bytes)
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let nativeDelegate {
            nativeDelegate.send(source: self, data: data)
        } else if let onTransportInput {
            onTransportInput(data)
        } else if let onConsoleInput {
            onConsoleInput(String(decoding: data, as: UTF8.self))
        } else {
            super.send(source: source, data: data)
        }
    }

    private var alternateScrollRemainder: CGFloat = 0

    override func bufferActivated(source: Terminal) {
        alternateScrollRemainder = 0
        if source.isCurrentBufferAlternate {
            source.buffer.changeHistorySize(source.options.scrollback)
        }
        // Recompute the follow-output state for the newly active viewport.
        scrollTo(row: source.buffer.yDisp)
        super.bufferActivated(source: source)
        updateAlternateScroller()
    }

    // Return true when the wheel was handled locally rather than sent as input.
    func scrollAlternateBuffer(with event: NSEvent) -> Bool {
        let terminal = getTerminal()
        let shiftBypassesMouse = event.modifierFlags.contains(.shift) && !terminal.mouseShiftCapture
        let reportsMouse = allowMouseReporting && !shiftBypassesMouse && terminal.mouseMode != .off
        guard terminal.isCurrentBufferAlternate, !reportsMouse else {
            alternateScrollRemainder = 0
            return false
        }
        let delta = event.scrollingDeltaY * scrollSensitivity
        guard delta != 0 else { return true }
        let lines: Int
        if event.hasPreciseScrollingDeltas {
            let cellHeight = getOptimalFrameSize().height / CGFloat(max(1, terminal.rows))
            guard cellHeight > 0 else { return true }
            alternateScrollRemainder += delta / cellHeight
            lines = Int(alternateScrollRemainder)
            alternateScrollRemainder -= CGFloat(lines)
        } else {
            lines = delta > 0 ? max(1, Int(delta)) : min(-1, Int(delta))
        }
        if lines > 0 { scrollUp(lines: lines) }
        if lines < 0 { scrollDown(lines: -lines) }
        updateAlternateScroller()
        return true
    }

    private var alternateScroller: NSScroller?

    // Locate the end of the populated buffer without copying its text.
    private func alternateHistoryLength(_ terminal: Terminal) -> Int {
        let buffer = terminal.buffer
        let first = buffer.totalLinesTrimmed
        var low = 0
        var high = buffer.getCorrectBufferLength(terminal.rows)
        while low < high {
            let middle = low + (high - low) / 2
            if terminal.getScrollInvariantLine(row: first + middle) != nil {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return max(0, low - terminal.rows)
    }

    private func updateAlternateScroller() {
        guard let scroller = alternateScroller else { return }
        let terminal = getTerminal()
        let history = terminal.isCurrentBufferAlternate ? alternateHistoryLength(terminal) : 0
        scroller.isHidden = history == 0
        guard history > 0 else { return }
        let position = Double(min(history, terminal.buffer.yDisp)) / Double(history)
        let proportion = CGFloat(terminal.rows) / CGFloat(terminal.rows + history)
        if scroller.doubleValue != position { scroller.doubleValue = position }
        if scroller.knobProportion != proportion { scroller.knobProportion = proportion }
    }

    override func viewWillDraw() {
        updateAlternateScroller()
        super.viewWillDraw()
    }

    override func scrolled(source terminal: Terminal, yDisp: Int) {
        super.scrolled(source: terminal, yDisp: yDisp)
        updateAlternateScroller()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateAlternateScroller()
    }

    @objc private func alternateScrollerActivated(_ scroller: NSScroller) {
        let terminal = getTerminal()
        guard terminal.isCurrentBufferAlternate else { return }
        switch scroller.hitPart {
        case .knob, .knobSlot:
            scroll(toPosition: scroller.doubleValue)
        case .decrementPage:
            scrollUp(lines: terminal.rows)
        case .incrementPage:
            scrollDown(lines: terminal.rows)
        default:
            return
        }
        updateAlternateScroller()
    }

    func configureScrollBar() {
        scrollerStyle = .legacy
        guard let scroller = subviews.compactMap({ $0 as? NSScroller }).first else { return }
        scroller.appearance = NSAppearance(named: .darkAqua)
        scroller.knobStyle = .light
        scroller.controlSize = .small
        if let width = scroller.constraints.first(where: { $0.firstAttribute == .width && $0.secondItem == nil }) {
            width.constant = NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy)
        }
        guard alternateScroller == nil else { return }
        // SwiftTerm disables its own scroller in the alternate buffer.
        let alternate = NSScroller()
        alternate.scrollerStyle = .legacy
        alternate.controlSize = .small
        alternate.appearance = scroller.appearance
        alternate.knobStyle = scroller.knobStyle
        alternate.isEnabled = true
        alternate.isHidden = true
        alternate.target = self
        alternate.action = #selector(alternateScrollerActivated(_:))
        alternate.translatesAutoresizingMaskIntoConstraints = false
        addSubview(alternate, positioned: .above, relativeTo: scroller)
        NSLayoutConstraint.activate([
            alternate.leadingAnchor.constraint(equalTo: scroller.leadingAnchor),
            alternate.trailingAnchor.constraint(equalTo: scroller.trailingAnchor),
            alternate.topAnchor.constraint(equalTo: scroller.topAnchor),
            alternate.bottomAnchor.constraint(equalTo: scroller.bottomAnchor)
        ])
        alternateScroller = alternate
        updateAlternateScroller()
    }

    private lazy var outputPipeline: TerminalOutputPipeline = {
        let pipeline = TerminalOutputPipeline()
        pipeline.deliver = { [weak self] visible, segments in
            guard let self else { return }
            if visible { onVisibleOutput?() }
            OutputHighlightApplier.feed(segments,
                currentForeground: { self.getTerminal().currentAttribute.fg },
                feed: { self.feedOutput($0[...]) })
        }
        return pipeline
    }()

    func flushPendingOutput() { outputPipeline.flush() }
    /// Overridable in tests; the app always uses the shared store.
    var highlightStore: OutputHighlightStore?
    private var normalSelectionColors: (background: NSColor, foreground: NSColor)?

    func setSearchSelectionHighlight(_ enabled: Bool) {
        if enabled {
            if normalSelectionColors == nil {
                normalSelectionColors = (selectedTextBackgroundColor, selectedTextForegroundColor)
            }
            selectedTextBackgroundColor = NSColor(srgbRed: 1, green: 0.82, blue: 0.12, alpha: 1)
            selectedTextForegroundColor = .black
        } else if let colors = normalSelectionColors {
            selectedTextBackgroundColor = colors.background
            selectedTextForegroundColor = colors.foreground
            normalSelectionColors = nil
        }
    }

    var onTerminalClick: (() -> Void)?
    private var characterDragPress: NSEvent?
    private var characterDragColumn: Int?

    private func selectsLocally(_ event: NSEvent) -> Bool {
        let terminal = getTerminal()
        return !allowMouseReporting || terminal.mouseMode == .off ||
            (event.modifierFlags.contains(.shift) && !terminal.mouseShiftCapture)
    }

    // Keep interior spaces intact, but exclude padding at the edges of a drag.
    private func textColumns(in row: Int, from first: Int, through last: Int) -> Range<Int>? {
        let terminal = getTerminal()
        guard let line = terminal.bufferLine(atRow: row) else { return nil }
        let limit = min(line.count, terminal.cols)
        var lower = min(first, limit)
        var upper = min(last + 1, limit)
        if lower > 0, line[lower - 1].width == 2 { lower -= 1 }
        func isBlank(_ col: Int) -> Bool {
            let character = terminal.getCharacter(for: line[col])
            return character == "\0" || character.isWhitespace
        }
        while upper > lower && isBlank(upper - 1) { upper -= 1 }
        while lower < upper && isBlank(lower) { lower += 1 }
        if upper > lower, line[upper - 1].width == 2 { upper = min(upper + 1, limit) }
        return lower..<upper
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press = characterDragPress, selectsLocally(event) else {
            super.mouseDragged(with: event)
            return
        }
        // Use SwiftTerm's own hit testing, including scrollback and display scaling.
        if characterDragColumn == nil {
            super.mouseDragged(with: press)
            characterDragColumn = selection.start.col
        }
        super.mouseDragged(with: event)
        guard let column = characterDragColumn, selection.active, selection.selectionMode == .character else { return }
        let anchor = Position(col: column, row: selection.start.row)
        let hit = selection.end
        // The higher endpoint is exclusive. When dragging backwards that is
        // the pressed cell, even after crossing the anchor several times.
        let backwards = Position.compare(hit, anchor) == .before
        var lower = backwards ? hit : anchor
        var upper = backwards ? anchor : hit
        let singleRow = lower.row == upper.row
        guard let columns = textColumns(in: upper.row, from: singleRow ? lower.col : 0, through: upper.col) else { return }
        if singleRow { lower.col = columns.lowerBound }
        upper.col = columns.upperBound
        // SwiftTerm paints one extra cell for a forward range ending at the last column.
        let reverse = backwards || (singleRow && upper.col == getTerminal().cols - 1)
        let start = reverse ? upper : lower
        if selection.start != start { selection.setSoftStart(bufferPosition: start) }
        selection.dragExtend(bufferPosition: reverse ? lower : upper)
    }

    override func mouseUp(with event: NSEvent) {
        characterDragPress = nil
        characterDragColumn = nil
        super.mouseUp(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        setSearchSelectionHighlight(false)
        onTerminalClick?()
        characterDragColumn = nil
        let extending = event.modifierFlags.contains(.shift) && selection.active
        characterDragPress = event.clickCount == 1 && !extending && selectsLocally(event) ? event : nil
        super.mouseDown(with: event)
        // SwiftTerm selects runs of unused cells on double-click and whole rows on triple-click.
        guard event.clickCount >= 2 else { return }
        let terminal = getTerminal()
        guard selectsLocally(event), let selection, selection.active else { return }
        if selection.selectionMode == .row {
            let start = selection.start
            guard let columns = textColumns(in: start.row, from: 0, through: terminal.cols - 1),
                  !columns.isEmpty else { selectNone(); return }
            let end = Position(col: columns.upperBound, row: start.row)
            if end.col == terminal.cols - 1 {
                selection.setSelection(start: end, end: start)
            } else {
                selection.setSelection(start: start, end: end)
            }
        } else if let text = getSelection(), text.allSatisfy({ $0.isWhitespace || $0 == "\0" }) {
            selectNone()
        }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let existingMenu = super.menu(for: event)
        guard let url = selectedWebURL() else { return existingMenu }
        let menu = existingMenu?.copy() as? NSMenu ?? NSMenu()
        if menu.items.isEmpty {
            let copy = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
        }
        let item = NSMenuItem(title: "Open Link in Browser", action: #selector(openSelectedWebURL(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        menu.insertItem(item, at: 0)
        return menu
    }

    private func selectedWebURL() -> URL? {
        guard let selection = getSelection(), selection.utf8.prefix(4097).count <= 4096 else { return nil }
        let text = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    @objc private func openSelectedWebURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    var onFindRequested: (() -> Void)?
    override func performFindPanelAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, item.tag == Int(NSFindPanelAction.showFindPanel.rawValue), let onFindRequested {
            onFindRequested(); return
        }
        super.performFindPanelAction(sender)
    }
    var onOutput: ((Data) -> Void)?
    var onVisibleOutput: (() -> Void)?
    var tracksUnreadOutput: (() -> Bool)?
    func markOutputRead() { outputPipeline.readGeneration &+= 1 }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        receiveOutput(slice, driver: nil)
    }

    func receiveOutput(_ slice: ArraySlice<UInt8>, driver: LibSSHDriver?) {
        guard !slice.isEmpty else { return }
        onOutput?(Data(slice))
        // SwiftTerm delivers process output on LocalProcess's dispatch queue, which defaults to
        // the main queue; the highlight store is main-actor isolated.
        MainActor.assumeIsolated {
            let store = highlightStore ?? OutputHighlightStore.shared
            outputPipeline.submit(slice, rules: store.enabled && !store.ruleSet.isEmpty ? store.ruleSet : nil,
                                  trackUnread: tracksUnreadOutput?() ?? true, driver: driver)
        }
    }
    var reconnectOnReturn: (() -> Bool)?
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var pasteTask: Task<Void, Never>?
    private var pasteGeneration = UUID()
    private var bracketTarget: InputTarget?

    func cancelPendingPaste() {
        pasteTask?.cancel(); pasteTask = nil; pasteGeneration = UUID()
        if let target = bracketTarget, inputTarget != nil, inputTarget == target {
            send(txt: "\u{1b}[201~")
        }
        bracketTarget = nil
    }
    override func paste(_ sender: Any) {
        guard inputTarget != nil || onConsolePaste != nil || onTransportInput != nil,
              let text = NSPasteboard.general.string(forType: .string) else { return }
        cancelPendingPaste()
        guard PasteSafety.needsConfirmation(text) else {
            if let onTransportInput { onTransportInput(Array(text.utf8)[...]) }
            else if let onConsolePaste { onConsolePaste(text, MultilinePasteOptions.load()) }
            else if nativeDelegate != nil { sendConfirmedPaste(text, options: MultilinePasteOptions()) }
            else { super.paste(sender) }
            return
        }
        let target = inputTarget
        let generation = pasteGeneration
        var pastedText = text
        var options = MultilinePasteOptions.load()
        if options.confirm {
            let panel = MultilinePastePanel(text: text, options: options)
            defer { panel.clearContents() }
            guard panel.run() == .OK, let result = panel.result, let edited = panel.pastedText else { return }
            pastedText = edited
            options = result
            options.save()
        }
        guard pasteGeneration == generation else { return }
        if let onTransportInput {
            sendTransportPaste(pastedText, options: options, send: onTransportInput)
            return
        }
        if let onConsolePaste {
            onConsolePaste(pastedText, options)
            return
        }
        // Send the confirmed editor contents, never a newer clipboard value or a new process.
        guard inputTarget != nil, inputTarget == target else { return }
        sendConfirmedPaste(pastedText, options: options)
    }
    private func sendTransportPaste(_ text: String, options: MultilinePasteOptions,
                                    send: @escaping (ArraySlice<UInt8>) -> Void) {
        guard options.delayEnabled && options.delayMilliseconds > 0 else {
            send(Array(text.utf8)[...])
            return
        }
        let chunks = PasteSafety.lineChunks(text)
        let generation = pasteGeneration
        pasteTask = Task { [weak self] in
            defer { if self?.pasteGeneration == generation { self?.cancelPendingPaste() } }
            for (index, chunk) in chunks.enumerated() {
                guard !Task.isCancelled, self?.pasteGeneration == generation else { return }
                send(Array(chunk.utf8)[...])
                if index + 1 < chunks.count {
                    do { try await Task.sleep(nanoseconds: UInt64(options.delayMilliseconds) * 1_000_000) }
                    catch { return }
                }
            }
        }
    }

    func sendConfirmedPaste(_ text: String, options: MultilinePasteOptions) {
        cancelPendingPaste()
        guard inputTarget != nil, !text.isEmpty else { return }
        let target = inputTarget
        let bracketed = getTerminal().bracketedPasteMode
        if bracketed { send(txt: "\u{1b}[200~") }
        let delayed = options.delayEnabled && options.delayMilliseconds > 0
        guard nativeDelegate != nil || delayed else {
            send(txt: text)
            if bracketed { send(txt: "\u{1b}[201~") }
            return
        }
        if bracketed { bracketTarget = target }
        let generation = pasteGeneration
        let milliseconds = options.delayMilliseconds
        let chunks = delayed ? PasteSafety.lineChunks(text) : [text]
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pasteGeneration == generation { self.cancelPendingPaste() } }
            for (index, chunk) in chunks.enumerated() {
                guard !Task.isCancelled, self.pasteGeneration == generation,
                      self.inputTarget != nil, self.inputTarget == target else { return }
                if let driver = self.nativeDelegate?.driver {
                    var bytes = chunk.utf8[...]
                    while !bytes.isEmpty {
                        let part = Array(bytes.prefix(32768))
                        while true {
                            guard !Task.isCancelled, self.pasteGeneration == generation, self.inputTarget == target else { return }
                            switch driver.enqueuePaste(part[...]) {
                            case .closed: return
                            case .sent: break
                            case .wait:
                                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                                continue
                            }
                            break
                        }
                        bytes = bytes.dropFirst(part.count)
                    }
                } else {
                    self.send(txt: chunk)
                }
                if index < chunks.count - 1 {
                    do { try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000) }
                    catch { return }
                }
            }
        }
    }
    func sendButtonActions(_ actions: [SendStringAction], canContinue: @escaping @MainActor () -> Bool) {
        cancelPendingPaste()
        guard inputTarget != nil else { return }
        let target = inputTarget
        let generation = pasteGeneration
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pasteGeneration == generation { self.cancelPendingPaste() } }
            for action in actions {
                guard !Task.isCancelled, self.pasteGeneration == generation, canContinue(),
                      self.inputTarget != nil, self.inputTarget == target else { return }
                switch action {
                case .text(let text): self.send(txt: text)
                case .pause:
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                    catch { return }
                }
            }
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelPendingPaste() }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor); self.scrollMonitor = nil }
        guard window != nil else { return }
        // SwiftTerm does not expose an overridable scrollWheel method.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window,
                  let content = self.window?.contentView,
                  let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil)
                                            ?? event.locationInWindow),
                  hit === self || hit.isDescendant(of: self),
                  self.scrollAlternateBuffer(with: event) else { return event }
            return nil
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  self.window?.firstResponder === self else { return event }
            if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "f", let onFindRequested = self.onFindRequested {
                onFindRequested(); return nil
            }
            if self.pasteTask != nil { self.cancelPendingPaste() }
            guard self.onConsoleInput == nil, (event.keyCode == 36 || event.keyCode == 76),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  self.reconnectOnReturn?() == true else { return event }
            return nil
        }
    }
    deinit {
        pasteTask?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
    }
}

// LocalProcessTerminalView ignores resize without a live local PTY.
// Forward the other delegate events to the existing view unchanged.
private final class NativeTerminalDelegate: TerminalViewDelegate {
    let driver: LibSSHDriver
    init(_ driver: LibSSHDriver) { self.driver = driver }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !driver.send(data) { NSSound.beep() }
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        driver.resize(cols: newCols, rows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) {
        (source as? ReconnectTerminalView)?.setTerminalTitle(source: source, title: title)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        (source as? ReconnectTerminalView)?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }
    func scrolled(source: TerminalView, position: Double) {
        (source as? ReconnectTerminalView)?.scrolled(source: source, position: position)
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func clipboardCopy(source: TerminalView, content: Data) {
        (source as? ReconnectTerminalView)?.clipboardCopy(source: source, content: content)
    }
    func clipboardRead(source: TerminalView) -> Data? {
        (source as? ReconnectTerminalView)?.clipboardRead(source: source)
    }
    func requestOpenLink(source: TerminalView, link: String, params: [String:String]) {
        (source as? ReconnectTerminalView)?.requestOpenLink(source: source, link: link, params: params)
    }
    func bell(source: TerminalView) { NSSound.beep() }
}
