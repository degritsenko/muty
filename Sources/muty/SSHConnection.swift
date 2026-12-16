import AppKit
import SwiftUI
import Combine
import SwiftTerm
import Darwin

@MainActor
final class SSHConnection: NSObject, ObservableObject, Identifiable, LocalProcessTerminalViewDelegate {
    nonisolated static let cleanup = DispatchGroup()
    let id = UUID()
    let transferQueueID: UUID
    @Published var profile: SessionProfile
    private(set) var connectedJumpProfile: SessionProfile?
    var resolveJumpProfile: ((UUID) throws -> SessionProfile)?
    var onSaveJumpPassword: ((SessionProfile, String) throws -> Void)?
    private var jumpBroker: AskpassBroker?
    private var proxyDirectory: URL?
    var onSavePassword: ((String) throws -> Void)?
    var onLogError: ((String) -> Void)?
    @Published var tabName: String?
    @Published var buttonBarSelection: ButtonBarSelection?
    let manual: Bool
    let temporary: Bool
    private(set) var ownsMasterProcess = false
    private let deferredStart: Bool
    private(set) var ignoreSavedPassword: Bool
    private var targetReceipt: SSHAuthenticationReceipt?
    private var jumpReceipt: SSHAuthenticationReceipt?
    var onSaveKeyPassphrase: ((UUID, String) throws -> Void)?
    private var pendingKeyPassphrases: [UUID: String] = [:]
    private var pendingTargetPassword: (() throws -> Void)?
    private var pendingJumpPassword: (() throws -> Void)?
    @Published var showingSFTP = false { didSet { if !showingSFTP { restoreSFTPOnReady = false; onTerminalShown?() } } }
    @Published private(set) var fileBrowser: SFTPBrowserModel?
    var hasActiveFilesOperation: Bool {
        profile.connectionType == .files && (fileBrowser?.copyingFiles == true || fileBrowser?.removing == true || fileBrowser?.transferQueue.running == true)
    }
    private var tunnelObservation: AnyCancellable?
    @Published private(set) var activeTunnels: ActiveTunnelManager? {
        didSet { tunnelObservation = activeTunnels?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() } }
    }
    var initialTunnelStartOverrides: [UUID: Bool] = [:]

    func tunnelStartOverrides(for rules: [PortForward]) -> [UUID: Bool] {
        if let activeTunnels { return activeTunnels.reconnectOverrides(for: rules) }
        let unchangedIDs = Set(rules.filter { rule in profile.forwards.contains(rule) }.map(\.id))
        return initialTunnelStartOverrides.filter { unchangedIDs.contains($0.key) }
    }

    @Published private(set) var canOpenSFTP = false { didSet { if canOpenSFTP { onSFTPReady?() } } }
    var transportReady: Bool { sharedTransport?.isReady == true }
    private var sharedTransport: SSHSharedTransport?
    @Published private(set) var status = "Not Started"
    @Published private(set) var negotiatedCipher: String?
    @Published private(set) var running = false
    @Published private(set) var error: String?
    @Published private(set) var remoteTitle: String?
    @Published var hasUnreadOutput = false
    var hasDisplayedTerminal = false
    var onTerminalOutput: (() -> Void)?
    var restoreSFTPOnReady = false
    var onSFTPReady: (() -> Void)?
    var onTerminalShown: (() -> Void)?
    @Published private(set) var isLogging = false
    @Published private(set) var logURL: URL?
    private var outputLog: SessionOutputLog?
    @Published private(set) var finishingLog = false
    var onLogNotice: ((String, URL?) -> Void)?
    private var lastLogOutput = ContinuousClock.now
    private var logDrain: Task<Void, Never>?

    private let startTime = Date()
    let terminal = ReconnectTerminalView(frame: .zero)
    private var broker: AskpassBroker?
    private var started = false
    private var stopping = false
    private var disconnectCleanupPending = false
    private var disconnectTask: Task<Void, Never>?
    private let disconnectCompletion = DispatchGroup()
    private var authenticationGeneration = UUID()
    private var childPID: pid_t = 0
    private var statusTimer: Timer?
    var keyLibrary: SSHKeyLibrary?
    private let credentials: any CredentialStore
    private let sshOptions: [String]
    private let knownHostsFile: URL
    private var shellEnvironment: [String]?
    private var shellExtraArguments = ["-x"]

    init(profile: SessionProfile, manual: Bool, temporary: Bool = false,
         credentials: any CredentialStore, knownHostsFile: URL = SSHNetworking.knownHostsFile, sshOptions: [String] = [], deferredStart: Bool = false, ignoreSavedPassword: Bool = false, transferQueueID: UUID = UUID(),
         transport: SSHSharedTransport? = nil) {
        self.transferQueueID = transferQueueID
        self.credentials = credentials
        self.sshOptions = sshOptions
        self.knownHostsFile = knownHostsFile
        self.profile = profile; self.manual = manual; self.temporary = temporary
        self.deferredStart = deferredStart
        self.sharedTransport = transport
        self.connectedJumpProfile = transport?.jumpProfile
        self.ignoreSavedPassword = ignoreSavedPassword
        if deferredStart { status = "Restored" }
        super.init()
        transport?.retain(self)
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
            var args = sshOptions + (try SSHNetworking.transportArguments(p, knownHostsFile: knownHostsFile))
            if p.authentication.supportsPassword {
                targetReceipt = try SSHAuthenticationReceipt()
                args = targetReceipt!.arguments + args
            }
            args += ["-N", "-T"]
            var env = ProcessInfo.processInfo.environment
            for key in Array(env.keys) where key.hasPrefix("MUTY_ASKPASS_") || key.hasPrefix("SSH_ASKPASS") {
                env.removeValue(forKey: key)
            }
            env["TERM"] = "xterm-256color"; env["COLORTERM"] = "truecolor"
            let targetAuth = try askpassEnvironment(for: p, jump: false)
            env.merge(targetAuth) { _, new in new }
            if p.x11Forwarding && p.sshEnabled && !p.tunnelOnly {
                let x11 = try SSHNetworking.x11Configuration()
                env["DISPLAY"] = x11.display
                let xauthPath = x11.xauth.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                args += ["-Y", "-o", "XAuthLocation=\"" + xauthPath + "\""]
                shellExtraArguments = ["-Y", "-o", "XAuthLocation=\"" + xauthPath + "\""]
            } else {
                args += ["-x"]
            }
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
                let jumpAuth = try askpassEnvironment(for: jump, jump: true)
                let destination = PortForward.address(p.host) + ":" + String(p.port)
                var jumpArgs = try SSHNetworking.transportArguments(jump, knownHostsFile: knownHostsFile) + ["-W", destination, "--", jump.host]
                if jump.authentication.supportsPassword {
                    jumpReceipt = try SSHAuthenticationReceipt()
                    jumpArgs = jumpReceipt!.arguments + jumpArgs
                }
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("muty-proxy-" + id.uuidString)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                proxyDirectory = dir
                let script = dir.appendingPathComponent("jump.sh")
                var contents = "#!/bin/sh\n"
                for (key, value) in jumpAuth.sorted(by: { $0.key < $1.key }) {
                    contents += "export " + key + "=" + SSHNetworking.quote(value) + "\n"
                }
                let proxyHelper = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
                    .deletingLastPathComponent().appendingPathComponent("muty-ssh-proxy").path
                guard FileManager.default.isExecutableFile(atPath: proxyHelper) else { throw MutyError("SSH proxy helper is missing. Rebuild muty.app.") }
                contents += "exec " + SSHNetworking.quote(proxyHelper) + " " + jumpArgs.map(SSHNetworking.quote).joined(separator: " ") + "\n"
                try Data(contents.utf8).write(to: script, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
                // ProxyCommand contains only our generated path; user data stays in the quoted launcher.
                args += ["-o", "ProxyCommand=/bin/sh " + SSHNetworking.quote(script.path).replacingOccurrences(of: "%", with: "%%")]
            }
            do {
                let transport = try SSHSharedTransport(profile: p, jumpProfile: connectedJumpProfile)
                sharedTransport = transport
                transport.retain(self)
                ownsMasterProcess = true
                args = transport.masterArguments + args
            }
            args += ["--", p.host]
            shellEnvironment = env.map { "\($0.key)=\($0.value)" }
            status = "Connecting"; running = true
            statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshStatus() }
            }
            guard let transport = sharedTransport else { throw MutyError("SSH transport is unavailable.") }
            terminal.onTransportInput = { [weak transport] data in transport?.send(data) }
            try transport.start(arguments: args, environment: env.map { "\($0.key)=\($0.value)" },
                                onData: { [weak self] data in self?.terminal.feedOutput(data) },
                                onExit: { [weak self] in self?.transportEnded() })
        } catch {
            discardPendingPasswords()
            releaseTransport()
            self.error = error.localizedDescription; status = "Start Failed"; running = false
            statusTimer?.invalidate(); statusTimer = nil
            broker?.stop(); broker = nil; stopJumpResources()
        }
    }

    func openFileBrowser(app: AppModel, initialDirectories: (left: String, right: String)? = nil, present: Bool = true) {
        guard profile.connectionType != .localShell else { return }
        if profile.connectionType == .files {
            if fileBrowser == nil {
                let stateID = temporary ? profile.id : transferQueueID
                let queue = app.transferQueue(for: transferQueueID, profileID: stateID, endpoint: "Local Files", jump: nil)
                func initialPath(_ path: String?, side: String) -> String? {
                    guard UserDefaults.standard.string(forKey: "sftp-" + side + "-" + stateID.uuidString) == nil,
                          let path else { return nil }
                    let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
                    var directory: ObjCBool = false
                    return expanded.hasPrefix("/") && FileManager.default.fileExists(atPath: expanded, isDirectory: &directory)
                        && directory.boolValue ? expanded : nil
                }
                queue.localPath = queue.localPath ?? initialPath(profile.filesLeftPath, side: "local")
                queue.remotePath = queue.remotePath ?? initialPath(profile.filesRightPath, side: "remote")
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
              running, let transport = sharedTransport, transport.isReady else {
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
        guard canOpenSFTP, running, let transport = sharedTransport, transport.isReady else { return nil }
        let args = transport.clientArguments() + ["-T", "-p", String(profile.port), "-l", profile.user, "-s", "--", profile.host, "sftp"]
        let stateID = transferQueueID
        let queue = app.transferQueue(for: stateID, profileID: temporary ? nil : profile.id, endpoint: profile.endpoint, jump: connectedJumpProfile)
        queue.localPath = FileManager.default.homeDirectoryForCurrentUser.path
        queue.remotePath = "."
        let sudoReadyMarker = "MUTY_SFTP_READY_" + UUID().uuidString
        func sudoScript(pty: Bool) -> String {
            let raw = pty ? "stty raw -echo || exit 1; " : ""
            let server = raw + "printf '%s' " + SSHNetworking.quote(sudoReadyMarker) + "; exec \"$1\" 2>/dev/null"
            return raw + "for p in /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server /usr/lib/ssh/sftp-server /usr/lib/sftp-server; do if test -x \"$p\"; then exec env LC_ALL=C sudo -S -p 'MUTY_SUDO_PASSWORD:' -- sh -c " + SSHNetworking.quote(server) + " muty-sftp \"$p\"; fi; done; printf 'External sftp-server not found' >&2; exit 1"
        }
        let destination = ["-p", String(profile.port), "-l", profile.user, "--", profile.host]
        let sudoArgs = transport.clientArguments() + ["-T"] + destination + [sudoScript(pty: false)]
        let sudoPTYArgs = transport.clientArguments() + ["-tt", "-e", "none"] + destination + [sudoScript(pty: true)]
        let browser = SFTPBrowserModel(sudoArguments: profile.user == "root" ? nil : sudoArgs,
                                      sudoPTYArguments: profile.user == "root" ? nil : sudoPTYArgs,
                                      sudoReadyMarker: sudoReadyMarker, loginIsRoot: profile.user == "root",
                                      client: SFTPClient(arguments: args), app: app, sessionID: profile.id,
                                      transferQueue: queue, endpoint: profile.endpoint,
                                      jumpEndpoint: connectedJumpProfile?.endpoint, temporary: temporary)
        browser.serverRemovalArguments = transport.clientArguments() + ["-T"] + destination
        return browser
    }

    private func releaseTransport() {
        canOpenSFTP = false
        if let transport = sharedTransport {
            let completion = disconnectCompletion
            completion.enter()
            transport.release(self) { completion.leave() }
            sharedTransport = nil
        }
    }

    private func askpassEnvironment(for node: SessionProfile, jump: Bool) throws -> [String: String] {
        if manual { return ["SSH_ASKPASS_REQUIRE": "never"] }
        let helper = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("muty-askpass").path
        guard FileManager.default.isExecutableFile(atPath: helper) else { throw MutyError("ASKPASS helper is missing.") }
        let server = AskpassBroker(credentials: credentials)
        let extra = try server.start(connectionID: jump ? UUID() : id, profileID: node.credentialID ?? node.id)
        if let keyID = node.keyID, node.authentication.supportsKey {
            server.keyPassphraseID = keyLibrary?.keys.first { $0.id == keyID }?.passphraseID
        }
        server.useSavedPassword = node.authentication.supportsPassword && (node.savePassword || node.credentialID != nil) && !ignoreSavedPassword
        server.interactivePrompt = { [weak self] prompt, isPassword, replacingSavedPassword, passwordRejected in
            guard let self else { return nil }
            if !isPassword, prompt.hasPrefix("Enter passphrase for key "), let keyID = node.keyID {
                self.pendingKeyPassphrases[keyID] = nil
                let generation = self.authenticationGeneration
                let panel = NativeSSHPasswordPanel(endpoint: node.endpoint, prompt: "Passphrase:",
                                                  canSave: self.onSaveKeyPassphrase != nil, replaceSaved: false, passphrase: true)
                defer { panel.clearSecrets() }
                guard panel.run() == .OK, !self.stopping, generation == self.authenticationGeneration,
                      let (secret, remember) = panel.result else { return nil }
                if remember { self.pendingKeyPassphrases[keyID] = secret }
                return secret
            }
            // A new prompt means the preceding candidate was rejected.
            if jump { self.pendingJumpPassword = nil }
            else { self.pendingTargetPassword = nil }
            let save: ((String) throws -> Void)?
            if jump {
                if let handler = self.onSaveJumpPassword { save = { try handler(node, $0) } }
                else { save = nil }
            } else { save = self.onSavePassword }
            let stage: ((String) -> Void)? = save.map { action in
                { [weak self] secret in
                    if jump { self?.pendingJumpPassword = { try action(secret) } }
                    else { self?.pendingTargetPassword = { try action(secret) } }
                }
            }
            let replacing = self.ignoreSavedPassword || replacingSavedPassword
            return self.promptForSecret(prompt, allowSave: isPassword && node.authentication.supportsPassword,
                                        endpoint: node.endpoint, save: stage, canSave: jump || !self.temporary,
                                        replaceSaved: replacing && node.savePassword, passwordRejected: passwordRejected)

        }
        server.onError = { [weak self] message in
            guard let self, !self.stopping else { return }
            self.error = message
        }
        if jump { jumpBroker = server } else { broker = server }
        return extra.merging(["SSH_ASKPASS": helper, "SSH_ASKPASS_REQUIRE": "force", "DISPLAY": "muty:0", "LC_ALL": "C"]) { _, new in new }
    }

    private func stopJumpResources() {
        jumpBroker?.stop(); jumpBroker = nil
        if let directory = proxyDirectory { try? FileManager.default.removeItem(at: directory) }
        proxyDirectory = nil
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

    private func commitAuthenticatedPasswords() {
        if transportReady {
            let pending = pendingKeyPassphrases
            pendingKeyPassphrases.removeAll()
            for (id, secret) in pending {
                do { try onSaveKeyPassphrase?(id, secret) }
                catch { self.error = "Key passphrase was not saved: " + error.localizedDescription }
            }
        }
        if jumpReceipt?.authenticated == true, let action = pendingJumpPassword {
            pendingJumpPassword = nil
            do { try action() } catch { self.error = "Jump-host password was not saved: " + error.localizedDescription }
        }
        if targetReceipt?.authenticated == true, let action = pendingTargetPassword {
            pendingTargetPassword = nil
            do { try action(); ignoreSavedPassword = false }
            catch { self.error = "Password was not saved: " + error.localizedDescription }
        }
    }
    private func discardPendingPasswords() {
        pendingKeyPassphrases.removeAll()
        pendingTargetPassword = nil; pendingJumpPassword = nil
        targetReceipt?.clear(); targetReceipt = nil
        jumpReceipt?.clear(); jumpReceipt = nil
    }

    private func startLocalShell() throws {
        let shell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? "/bin/zsh"
        guard shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else {
            throw MutyError("Your default shell is not executable: \(shell)")
        }
        let workingDirectory = FileManager.default.homeDirectoryForCurrentUser.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &isDirectory),
              isDirectory.boolValue, access(workingDirectory, R_OK | X_OK) == 0 else {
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
        broker?.stop(); broker = nil; stopJumpResources()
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
        statusTimer?.invalidate(); statusTimer = nil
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
        let retainMaster = ownsMasterProcess && sharedTransport?.hasOtherOwners == true
        discardPendingPasswords()
        broker?.stop(); broker = nil
        releaseTransport()
        terminal.onTransportInput = nil
        stopChildProcess()
        if !retainMaster { stopJumpResources(); ownsMasterProcess = false }
        running = false
        status = profile.connectionType == .localShell ? "Shell Stopped" : "Disconnected"
        negotiatedCipher = nil
    }

    func finishRetainedTransport() {
        stopJumpResources()
        ownsMasterProcess = false
    }

    private func transportEnded() {
        guard !stopping else { return }
        if let diagnostic = sharedTransport?.diagnosticOutput, !diagnostic.isEmpty {
            terminal.feedOutput(Array(("\r\n" + diagnostic + "\r\n").utf8)[...])
        }
        disconnect()
    }

    private(set) var authenticationReusable = true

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

    private func refreshStatus() {
        guard running else { return }
        commitAuthenticatedPasswords()
        // A live child alone cannot prove SSH authentication. Do not infer success
        // by scanning shell prompts or remote-controlled terminal output.
        if activeTunnels == nil, let transport = sharedTransport, transport.isReady {
            if transport.tunnelManager == nil {
                transport.tunnelManager = ActiveTunnelManager(transport: transport, rules: profile.forwards, reconnectOverrides: initialTunnelStartOverrides)
                transport.tunnelManager?.startConfigured()
            }
            activeTunnels = transport.tunnelManager
        }
        let ready = transportReady
        let sftpAvailable = profile.sftpEnabled && !profile.tunnelOnly && ready
        if canOpenSFTP != sftpAvailable { canOpenSFTP = sftpAvailable }
        if ready {
            if terminal.onTransportInput != nil { terminal.onTransportInput = nil }
            if profile.sshEnabled, !profile.tunnelOnly, childPID == 0,
               let transport = sharedTransport {
                let arguments = transport.clientArguments() + shellExtraArguments + ["-tt", "-p", String(profile.port), "-l", profile.user, "--", profile.host]
                terminal.startProcess(executable: "/usr/bin/ssh", args: arguments, environment: shellEnvironment,
                                      currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
                childPID = terminal.process.shellPid
                if childPID <= 0 { disconnect(); return }
            }
            if negotiatedCipher == nil, let cipher = sharedTransport?.negotiatedCipher {
                negotiatedCipher = cipher
            }
            if status != "Connected" { status = "Connected" }
        }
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
        if disconnectCleanupPending {
            childPID = 0
            return
        }
        if !stopping, exitCode != 0, let transport = sharedTransport {
            let diagnostics = transport.diagnosticOutput
            if !diagnostics.isEmpty { terminal.feedOutput(Array(diagnostics.utf8)[...]) }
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
        let retainMaster = ownsMasterProcess && sharedTransport?.hasOtherOwners == true
        releaseTransport()
        broker?.stop(); broker = nil
        if !retainMaster { stopJumpResources(); ownsMasterProcess = false }
        running = false; childPID = 0
        statusTimer?.invalidate(); statusTimer = nil
        guard !stopping else { status = profile.connectionType == .localShell ? "Shell Stopped" : "Disconnected"; return }
        status = profile.connectionType == .localShell ? "Shell Stopped" : "Disconnected"
    }
}

final class ReconnectTerminalView: LocalProcessTerminalView {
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
        if let onTransportInput {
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

    private var highlightTransformer = OutputHighlightTransformer()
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
    override func mouseDown(with event: NSEvent) {
        setSearchSelectionHighlight(false)
        onTerminalClick?()
        super.mouseDown(with: event)
        // SwiftTerm selects runs of unused cells on double-click and whole rows on triple-click.
        guard event.clickCount >= 2 else { return }
        let terminal = getTerminal()
        let shiftBypassesMouse = event.modifierFlags.contains(.shift) && !terminal.mouseShiftCapture
        guard !allowMouseReporting || terminal.mouseMode == .off || shiftBypassesMouse,
              let selection, selection.active else { return }
        if selection.selectionMode == .row {
            let start = selection.start
            guard let line = terminal.bufferLine(atRow: start.row) else { return }
            for col in (0..<min(line.count, terminal.cols)).reversed() {
                let cell = line[col]
                let character = terminal.getCharacter(for: cell)
                guard cell.width > 0, character != "\0", !character.isWhitespace else { continue }
                let end = Position(col: col + Int(cell.width), row: start.row)
                // SwiftTerm includes the last column for forward selections ending there.
                if end.col == terminal.cols - 1 {
                    selection.setSelection(start: end, end: start)
                } else {
                    selection.setSelection(start: start, end: end)
                }
                return
            }
            selectNone()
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
    override func dataReceived(slice: ArraySlice<UInt8>) {
        guard !slice.isEmpty else { return }
        onOutput?(Data(slice))
        // SwiftTerm delivers process output on LocalProcess's dispatch queue, which defaults to
        // the main queue; the highlight store is main-actor isolated.
        MainActor.assumeIsolated {
            let store = highlightStore ?? OutputHighlightStore.shared
            guard store.enabled, !store.ruleSet.isEmpty else {
                // Keep the parser state in sync while disabled, so enabling in the middle of
                // an escape sequence cannot inject SGR bytes into it.
                highlightTransformer.consume(slice)
                if highlightTransformer.containsVisibleText { onVisibleOutput?() }
                feedOutput(slice)
                return
            }
            let segments = highlightTransformer.process(slice, ruleSet: store.ruleSet)
            if highlightTransformer.containsVisibleText { onVisibleOutput?() }
            OutputHighlightApplier.feed(segments,
                currentForeground: { self.getTerminal().currentAttribute.fg },
                feed: { self.feedOutput($0[...]) })
        }
    }
    var reconnectOnReturn: (() -> Bool)?
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var pasteTask: Task<Void, Never>?
    private var pasteGeneration = UUID()
    private var pasteBracketPID: pid_t?

    func cancelPendingPaste() {
        pasteTask?.cancel(); pasteTask = nil; pasteGeneration = UUID()
        if let pid = pasteBracketPID, process.running, process.shellPid == pid {
            send(txt: "\u{1b}[201~")
        }
        pasteBracketPID = nil
    }
    override func paste(_ sender: Any) {
        guard process.running || onConsolePaste != nil || onTransportInput != nil,
              let text = NSPasteboard.general.string(forType: .string) else { return }
        cancelPendingPaste()
        guard PasteSafety.needsConfirmation(text) else {
            if let onTransportInput { onTransportInput(Array(text.utf8)[...]) }
            else if let onConsolePaste { onConsolePaste(text, MultilinePasteOptions.load()) }
            else { super.paste(sender) }
            return
        }
        let pid = process.shellPid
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
        guard process.running, process.shellPid == pid else { return }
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
        guard process.running, !text.isEmpty else { return }
        let pid = process.shellPid
        let bracketed = getTerminal().bracketedPasteMode
        if bracketed { send(txt: "\u{1b}[200~") }
        guard options.delayEnabled && options.delayMilliseconds > 0 else {
            send(txt: text)
            if bracketed { send(txt: "\u{1b}[201~") }
            return
        }
        if bracketed { pasteBracketPID = pid }
        let generation = pasteGeneration
        let milliseconds = options.delayMilliseconds
        let chunks = PasteSafety.lineChunks(text)
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pasteGeneration == generation { self.cancelPendingPaste() } }
            for (index, chunk) in chunks.enumerated() {
                guard !Task.isCancelled, self.pasteGeneration == generation,
                      self.process.running, self.process.shellPid == pid else { return }
                self.send(txt: chunk)
                if index < chunks.count - 1 {
                    do { try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000) }
                    catch { return }
                }
            }
        }
    }
    func sendButtonActions(_ actions: [SendStringAction], canContinue: @escaping @MainActor () -> Bool) {
        cancelPendingPaste()
        guard process.running else { return }
        let pid = process.shellPid
        let generation = pasteGeneration
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pasteGeneration == generation { self.cancelPendingPaste() } }
            for action in actions {
                guard !Task.isCancelled, self.pasteGeneration == generation, canContinue(),
                      self.process.running, self.process.shellPid == pid else { return }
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
