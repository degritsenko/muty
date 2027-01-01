import Foundation
import Darwin
import CLibSSH

// One driver per authenticated connection. All libssh calls, including free,
// run on the owner thread. Other threads exchange bytes and immutable requests.
final class LibSSHDriver: @unchecked Sendable {
    struct Prompt {
        let text: String
        let echo: Bool
    }
    enum Challenge {
        case interactive(instructions: String, prompts: [Prompt])
        case trust(String)
        case passphrase(rejected: Bool)
        case password(rejected: Bool)
    }
    struct Authentication {
        let method: String
        let usedPassword: Bool
    }

    enum Event {
        case ready(cipher: String, mac: String?, kex: String, server: String?, authentication: Authentication)
        case x11Unavailable(String)
        case output([UInt8], LibSSHDriver)
        case traffic(rx: UInt64, tx: UInt64)
        case roundTrip(Int?)
        case jumpAuthenticated(Bool)
        case ended(String?)
    }
    typealias Ask = @MainActor (Challenge) throws -> [String]?
    typealias Notify = @MainActor (Event) -> Void

    private let expectedFingerprint: String?
    private let profile: SessionProfile
    private let hosts: URL
    private let ask: Ask
    private let notify: Notify
    private let lock = NSLock()
    private let wake: [Int32]
    private let forwards = NativeForwards()
    private var changes: [NativeForwards.Change] = []
    private var jump: LibSSHDriver?
    private var bridge: (host: String, port: Int, socket: FileHandle)?
    private var upstream: FileHandle?
    private let jumpReady = DispatchSemaphore(value: 0)
    private var jumpResult: Result<Void, Error>?
    private var stopped = false
    private var finished = false
    private var completions: [@Sendable () -> Void] = []
    private var pending: [Request] = []
    private var input = Data()
    private var size: (Int32, Int32)?
    private var outstanding = 0
    private var outstandingChunks = 0

    // Return read credit only after SwiftTerm has consumed the batch.
    func consumedOutput(_ count: Int) {
        lock.lock()
        outstanding -= count
        outstandingChunks -= 1
        lock.unlock()
        signal()
    }


    // Owner-thread state
    private var session: ssh_session!
    private var shell: ssh_channel?
    private var links: [Link] = []
    private var resizing: (Int32, Int32)?
    private var wakeRequested = false

    func didWake() {
        jump?.didWake()
        lock.lock(); wakeRequested = true; lock.unlock()
        signal()
    }

    init(profile: SessionProfile, hosts: URL, expectedFingerprint: String? = nil, ask: @escaping Ask, notify: @escaping Notify) throws {
        self.expectedFingerprint = expectedFingerprint
        self.profile = profile
        self.hosts = hosts
        self.ask = ask
        self.notify = notify
        wake = try Self.pair()
    }

    // A separate owner services the bastion while the target authenticates.
    // The target socket is private and never listens on a local TCP port.
    func via(_ node: SessionProfile, expectedFingerprint: String? = nil, ask: @escaping Ask) throws {
        let sockets = try Self.pair()
        let pipe = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        upstream = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        let bastion = try LibSSHDriver(profile: node, hosts: hosts, expectedFingerprint: expectedFingerprint, ask: ask) { [weak self] event in
            guard let self else { return }
            switch event {
            case .ready(_, _, _, _, let authentication):
                self.notify(.jumpAuthenticated(authentication.usedPassword))
                self.lock.withLock { self.jumpResult = .success(()) }
                self.jumpReady.signal()
            case .ended(let reason):
                self.lock.withLock {
                    if self.jumpResult == nil {
                        self.jumpResult = .failure(reason.map { MutyError("Jump host: " + $0) } ?? CancellationError())
                    }
                }
                self.jumpReady.signal()
            case .traffic: self.notify(event)
            default: break
            }
        }
        bastion.bridge = (profile.host, profile.port, pipe)
        jump = bastion
    }

    func changeTunnel(_ rule: PortForward, start: Bool) async throws {
        try rule.validate()
        var listener: FileHandle?
        if start && rule.kind != .remote {
            listener = try await Task.detached {
                var owner: pid_t = 0
                let fd = muty_endpoint_checked(rule.bindAddress, Int32(rule.listenPort), 1, &owner)
                guard fd >= 0 else {
                    let code = errno
                    guard code == EADDRINUSE else {
                        throw MutyError("Cannot listen on \(rule.bindAddress):\(rule.listenPort): \(String(cString: strerror(code))).")
                    }
                    let message = "Port \(rule.listenPort) is already in use"
                    if owner == getpid() { throw MutyError(message + " by another muty tunnel.") }
                    var name = [CChar](repeating: 0, count: 256)
                    if owner > 0, proc_name(owner, &name, UInt32(name.count)) > 0 {
                        throw MutyError(message + " by \(String(cString: name)) (PID \(owner)).")
                    }
                    throw MutyError(message + ".")
                }
                return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }.value
        }
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            lock.lock()
            guard !stopped else { lock.unlock(); result.resume(throwing: CancellationError()); return }
            changes.append(.init(rule: rule, start: start, listener: listener, result: result))
            lock.unlock()
            signal()
        }
    }

    private static func pair() throws -> [Int32] {
        var fds = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EMFILE) }
        for fd in fds {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                for socket in fds { Darwin.close(socket) }
                throw MutyError("Cannot configure the SSH channel.")
            }
        }
        return fds
    }

    deinit { for fd in wake { Darwin.close(fd) } }

    private func signal() {
        var byte: UInt8 = 1
        while Darwin.write(wake[1], &byte, 1) < 0 && errno == EINTR {}
    }

    func start(cols: Int, rows: Int) {
        Thread.detachNewThread { [self] in
            var failure: String?
            do { try run(cols: Int32(cols), rows: Int32(rows)) }
            catch is CancellationError {}
            catch { failure = error.localizedDescription }
            forwards.close()
            bridge = nil
            if let shell { ssh_channel_free(shell) }
            for link in links { link.finish() }
            links.removeAll()
            if session != nil { ssh_disconnect(session); ssh_free(session); session = nil }
            upstream = nil
            if let jump {
                let done = DispatchSemaphore(value: 0)
                jump.stop { done.signal() }
                done.wait()
            }
            lock.lock()
            stopped = true
            for change in changes { change.result.resume(throwing: CancellationError()) }
            changes.removeAll()
            pending.removeAll()
            input = Data()
            let completions = self.completions
            self.completions.removeAll()
            finished = true
            lock.unlock()
            emit(.ended(failure))
            for completion in completions { completion() }
        }
    }

    func stop(_ completion: @escaping @Sendable () -> Void) {
        lock.lock()
        if finished { lock.unlock(); completion(); return }
        stopped = true
        completions.append(completion)
        lock.unlock()
        signal()
    }

    func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        lock.lock(); size = (Int32(cols), Int32(rows)); lock.unlock()
        signal()
    }

    enum PasteResult { case sent, wait, closed }

    func enqueuePaste(_ bytes: ArraySlice<UInt8>) -> PasteResult {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return .closed }
        // Leave space for interactive input and the closing bracketed-paste marker.
        guard input.count + bytes.count <= 256 * 1024 else { return .wait }
        input.append(contentsOf: bytes)
        signal()
        return .sent
    }

    func send(_ bytes: ArraySlice<UInt8>) -> Bool {
        lock.lock()
        guard !stopped, bytes.count <= 4 * 1024 * 1024 - input.count else { lock.unlock(); return false }
        input.append(contentsOf: bytes)
        lock.unlock()
        signal()
        return true
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { [notify] in notify(event) }
    }

    private func check() throws {
        lock.lock(); let cancelled = stopped; lock.unlock()
        if cancelled { throw CancellationError() }
    }

    private func challenge(_ challenge: Challenge) throws -> String {
        guard let value = try responses(challenge).first else { throw CancellationError() }
        return value
    }

    private func responses(_ challenge: Challenge) throws -> [String] {
        final class Answer: @unchecked Sendable {
            let ready = DispatchSemaphore(value: 0)
            var value: Result<[String]?, Error>?
        }
        let answer = Answer()
        DispatchQueue.main.async { [ask] in
            answer.value = Result { try ask(challenge) }
            answer.ready.signal()
        }
        while answer.ready.wait(timeout: .now() + .milliseconds(100)) == .timedOut { try check() }
        try check()
        guard let secret = try answer.value?.get() else { throw CancellationError() }
        return secret
    }

    private func negotiationError(_ detail: String) -> String? {
        let prefix = "kex error : no match for method "
        guard detail.hasPrefix(prefix), let server = detail.range(of: ": server [") else { return nil }
        let method = detail[..<server.lowerBound].dropFirst(prefix.count)
        let category: String
        switch method {
        case "kex algos": category = "key exchange algorithm (KEX)"
        case "server host key algo": category = "host key algorithm"
        case "encryption client->server", "encryption server->client": category = "cipher"
        case "mac algo client->server", "mac algo server->client": category = "integrity algorithm (MAC)"
        default: return nil
        }
        let message = "No compatible SSH " + category + "."
        let offered = detail[server.upperBound...].prefix { $0 != "]" }
        guard !offered.isEmpty, offered.utf8.allSatisfy({ (33...126).contains($0) }) else { return message }
        if category == "cipher", offered.split(separator: ",").allSatisfy({ $0.hasSuffix("-cbc") }) {
            return message + " Server offers only CBC ciphers. Enable AES-CTR on the server if supported."
        }
        return message + " Server offers: " + offered.replacingOccurrences(of: ",", with: ", ")
    }

    private func failure(_ stage: String) -> MutyError {
        let detail = String(cString: ssh_get_error(UnsafeMutableRawPointer(session)))
        if stage == "SSH connect", let message = negotiationError(detail) { return MutyError(message) }
        return MutyError(detail.isEmpty ? stage : stage + ": " + detail)
    }

    private func wait(_ extra: [pollfd] = [], timeout: Int32 = 1000) throws {
        try check()
        let events = POLLIN | (ssh_get_poll_flags(session) & SSH_WRITE_PENDING != 0 ? POLLOUT : 0)
        var fds = [pollfd(fd: wake[0], events: Int16(POLLIN), revents: 0),
                   pollfd(fd: ssh_get_fd(session), events: Int16(events), revents: 0)] + extra
        let count = nfds_t(fds.count)
        let rc = poll(&fds, count, timeout)
        if rc < 0 && errno != EINTR { throw MutyError("SSH socket polling failed.") }
        if fds[0].revents != 0 {
            var bytes = [UInt8](repeating: 0, count: 256)
            while Darwin.read(wake[0], &bytes, bytes.count) > 0 {}
        }
        try check()
    }

    private func retry(_ stage: String, auth: Bool = false, _ call: () -> Int32) throws -> Int32 {
        let deadline = SuspendingClock.now.advanced(by: .seconds(20))
        while true {
            try check()
            let rc = call()
            if rc != (auth ? SSH_AUTH_AGAIN.rawValue : SSH_AGAIN) {
                guard rc >= 0 else { throw failure(stage) }
                return rc
            }
            guard SuspendingClock.now < deadline else { throw MutyError(stage + " timed out.") }
            try wait()
        }
    }

    private func verifyHost() throws {
        var entry: UnsafeMutablePointer<CChar>?
        guard ssh_session_export_known_hosts_entry(session, &entry) == SSH_OK, let entry else {
            throw failure("Cannot read SSH host key")
        }
        defer { ssh_string_free_char(entry) }
        let line = String(cString: entry)
        try SSHHostKeyStore.verify(file: hosts, profile: profile, entry: line) { fingerprint in
            try challenge(.trust(fingerprint)) == "yes"
        }
    }

    private func authenticate() throws -> Authentication {
        var keyAccepted = false
        let initial = try retry("Check SSH authentication methods", auth: true) {
            ssh_userauth_none(session, nil)
        }
        guard initial == SSH_AUTH_DENIED.rawValue else {
            throw MutyError("The SSH server did not require a supported authentication method.")
        }
        if profile.authentication.supportsKey {
            guard let path = profile.identityFile else { throw MutyError("Choose an SSH key.") }
            try SSHKeyLibrary.validateConnectionKey(URL(fileURLWithPath: path))
            var key: ssh_key?
            var passphrase = ""
            for attempt in 0...3 {
                if ssh_pki_import_privkey_file(path, passphrase, nil, nil, &key) == SSH_OK { break }
                guard attempt < 3 else { throw MutyError("Could not unlock the SSH key.") }
                passphrase = try challenge(.passphrase(rejected: attempt > 0))
                guard !passphrase.utf8.contains(0) else { throw MutyError("Invalid passphrase.") }
            }
            guard let key else { throw MutyError("Invalid SSH key.") }
            defer { ssh_key_free(key) }
            // Check the actual unlocked handle, including after a file swap during a prompt.
            if let expectedFingerprint, try SSHKeyLibrary.keyFingerprint(key) != expectedFingerprint {
                throw MutyError("SSH key changed. Verify the file and select the correct key.")
            }
            let rc = try retry("SSH key authentication", auth: true) {
                ssh_userauth_publickey(session, nil, key)
            }
            if rc == SSH_AUTH_SUCCESS.rawValue {
                return Authentication(method: "SSH Key", usedPassword: false)
            }
            keyAccepted = rc == SSH_AUTH_PARTIAL.rawValue
            if keyAccepted && !profile.authentication.supportsPassword {
                return try finishInteractive(prefix: "SSH Key + ")
            }
            guard profile.authentication.supportsPassword,
                  rc == SSH_AUTH_PARTIAL.rawValue || rc == SSH_AUTH_DENIED.rawValue else {
                throw failure("SSH key authentication failed")
            }
        }
        let prefix = keyAccepted ? "SSH Key + " : ""
        var interactiveUnavailable = false
        var attempts = 0
        while attempts < 3 {
            let methods = UInt32(ssh_userauth_list(session, nil))
            let passwordAllowed = methods & SSH_AUTH_METHOD_PASSWORD != 0
            let interactiveAllowed = !interactiveUnavailable && methods & SSH_AUTH_METHOD_INTERACTIVE != 0
            // After a stale saved password, offer one ordinary password retry
            // before switching to a server-defined challenge that cannot be saved.
            let retryPassword = attempts == 1 && (profile.savePassword || profile.credentialID != nil)
            if interactiveAllowed && (!passwordAllowed || (attempts > 0 && !retryPassword)) {
                switch try authenticateInteractive(rejected: attempts > 0, prefix: prefix) {
                case .success(let authentication): return authentication
                case .rejected: attempts += 1
                case .noPrompt:
                    // Some servers advertise keyboard-interactive but deny it without asking.
                    // Retry password only if still offered, without consuming a password attempt.
                    interactiveUnavailable = true
                }
                continue
            }
            guard passwordAllowed else {
                if attempts > 0 { break }
                throw MutyError("The SSH server does not offer password authentication.")
            }
            let password = try challenge(.password(rejected: attempts > 0))
            guard !password.utf8.contains(0) else { throw MutyError("Invalid password.") }
            attempts += 1
            let rc = try retry("Password authentication", auth: true) {
                ssh_userauth_password(session, nil, password)
            }
            if rc == SSH_AUTH_SUCCESS.rawValue {
                return Authentication(method: prefix + "Password", usedPassword: true)
            }
            if rc == SSH_AUTH_PARTIAL.rawValue {
                return try finishInteractive(prefix: prefix + "Password + ")
            }
            guard rc == SSH_AUTH_DENIED.rawValue else { throw failure("Additional authentication required") }
        }
        throw MutyError("SSH password rejected.")
    }

    private func finishInteractive(prefix: String) throws -> Authentication {
        guard UInt32(ssh_userauth_list(session, nil)) & SSH_AUTH_METHOD_INTERACTIVE != 0,
              case .success(let result) = try authenticateInteractive(rejected: false, prefix: prefix, allowSaved: false)
        else { throw MutyError("Additional SSH authentication failed or is unsupported.") }
        return result
    }

    private enum InteractiveResult {
        case success(Authentication), rejected, noPrompt
    }

    private func authenticateInteractive(rejected: Bool, prefix: String, allowSaved: Bool = true) throws -> InteractiveResult {
        var answered = false
        var usedPassword = false
        var instructions = ""
        for _ in 0..<32 {
            let rc = try retry("Keyboard-interactive authentication", auth: true) {
                ssh_userauth_kbdint(session, nil, nil)
            }
            switch rc {
            case SSH_AUTH_SUCCESS.rawValue:
                return .success(Authentication(method: prefix + "Keyboard-interactive", usedPassword: usedPassword))
            case SSH_AUTH_DENIED.rawValue: return answered ? .rejected : .noPrompt
            case SSH_AUTH_INFO.rawValue:
                let count = ssh_userauth_kbdint_getnprompts(session)
                guard (0...32).contains(count) else { throw MutyError("Invalid SSH prompt count.") }
                for raw in [ssh_userauth_kbdint_getname(session), ssh_userauth_kbdint_getinstruction(session)] {
                    guard let raw else { continue }
                    let message = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !message.isEmpty {
                        if !instructions.isEmpty { instructions += "\n" }
                        instructions += message
                    }
                }
                guard instructions.utf8.count <= 32768 else { throw MutyError("SSH instructions too long.") }
                if count == 0 { continue }
                var prompts: [Prompt] = []
                for i in 0..<count {
                    var echo: CChar = 0
                    guard let raw = ssh_userauth_kbdint_getprompt(session, UInt32(i), &echo) else {
                        throw MutyError("Missing SSH prompt.")
                    }
                    let text = String(cString: raw)
                    guard text.utf8.count <= 4096 else { throw MutyError("SSH prompt too long.") }
                    prompts.append(Prompt(text: text, echo: echo != 0))
                }
                let values: [String]
                let first = prompts[0]
                // Only a standalone initial password may access the vault.
                if allowSaved, !answered, count == 1, !first.echo, instructions.isEmpty,
                   ["password:", "password"].contains(first.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                    values = [try challenge(.password(rejected: rejected))]
                    usedPassword = true
                } else {
                    values = try responses(.interactive(instructions: instructions, prompts: prompts))
                    usedPassword = false
                }
                guard values.count == prompts.count else { throw MutyError("Incomplete SSH response.") }
                for (i, value) in values.enumerated() {
                    guard !value.utf8.contains(0), ssh_userauth_kbdint_setanswer(session, UInt32(i), value) == SSH_OK else {
                        throw MutyError("Cannot submit SSH response.")
                    }
                }
                instructions = ""
                answered = true
            default: throw failure("Additional authentication required")
            }
        }
        throw MutyError("Too many keyboard-interactive authentication rounds.")
    }

    private static func macDescription(incoming: String, outgoing: String, received: String?, sent: String?) -> String? {
        func separateMAC(_ name: String?, cipher: String) -> String? {
            guard !cipher.contains("-gcm"), !cipher.contains("-poly1305") else { return nil }
            return name
        }
        let rx = separateMAC(received, cipher: incoming)
        let tx = separateMAC(sent, cipher: outgoing)
        if rx == tx { return rx }
        return [rx.map { "↓ " + $0 }, tx.map { "↑ " + $0 }].compactMap { $0 }.joined(separator: " · ")
    }

    private func run(cols: Int32, rows: Int32) throws {
        if let jump {
            jump.start(cols: 0, rows: 0)
            while jumpReady.wait(timeout: .now() + .milliseconds(100)) == .timedOut { try check() }
            try lock.withLock { try jumpResult?.get() }
        }
        session = ssh_new()
        guard session != nil else { throw MutyError("Cannot allocate SSH session.") }
        var config: Int32 = 0
        var port = UInt32(profile.port)
        var timeout = 20
        guard ssh_options_set(session, SSH_OPTIONS_PROCESS_CONFIG, &config) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_HOST, profile.host) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_PORT, &port) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_USER, profile.user) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_TIMEOUT, &timeout) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_KNOWNHOSTS, hosts.path) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_GLOBAL_KNOWNHOSTS, "/dev/null") == SSH_OK
        else { throw failure("SSH configuration failed") }
        if profile.allowLegacySHA1 {
            guard ssh_options_set(session, SSH_OPTIONS_HOSTKEYS, "+ssh-rsa") == SSH_OK,
                  ssh_options_set(session, SSH_OPTIONS_HMAC_C_S, "+hmac-sha1") == SSH_OK,
                  ssh_options_set(session, SSH_OPTIONS_HMAC_S_C, "+hmac-sha1") == SSH_OK,
                  ssh_options_set(session, SSH_OPTIONS_KEY_EXCHANGE, "+diffie-hellman-group14-sha1") == SSH_OK
            else { throw failure("Legacy SSH configuration failed") }
        }
        let ciphers = "+aes256-cbc,aes192-cbc,aes128-cbc"
        guard ssh_options_set(session, SSH_OPTIONS_CIPHERS_C_S, ciphers) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_CIPHERS_S_C, ciphers) == SSH_OK
        else { throw failure("Legacy AES-CBC configuration failed") }
        if let upstream {
            var fd = upstream.fileDescriptor
            guard ssh_options_set(session, SSH_OPTIONS_FD, &fd) == SSH_OK else { throw failure("Cannot attach jump host") }
        }
        ssh_set_blocking(session, 0)
        _ = try retry("SSH connect") { ssh_connect(session) }
        if jump == nil { muty_tcp_keepalive(session) }
        try verifyHost()
        let authentication = try authenticate()
        let server = ssh_get_serverbanner(session).flatMap { banner -> String? in
            let fields = String(cString: banner).split(separator: "-", maxSplits: 2)
            guard fields.count == 3, fields[0] == "SSH",
                  let software = fields[2].split(whereSeparator: \.isWhitespace).first,
                  software.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            return String(software.prefix(48))
        }
        try forwards.install(session) { [weak self] in self?.signal() }
        let isBastion = bridge != nil
        if let bridge {
            guard let channel = ssh_channel_new(session) else { throw failure("Cannot allocate jump channel") }
            do {
                _ = try retry("Jump host forwarding") {
                    ssh_channel_open_forward(channel, bridge.host, Int32(bridge.port), "127.0.0.1", 0)
                }
            } catch { ssh_channel_free(channel); throw error }
            forwards.bridge(channel, bridge.socket)
            self.bridge = nil
        } else if profile.sshEnabled && !profile.tunnelOnly {
            guard let channel = ssh_channel_new(session) else { throw failure("Cannot allocate terminal") }
            shell = channel
            _ = try retry("Open terminal") { ssh_channel_open_session(channel) }
            _ = try retry("Request PTY") {
                ssh_channel_request_pty_size(channel, "xterm-256color", max(1, cols), max(1, rows))
            }
            if profile.x11Forwarding {
                // Local display setup is optional. Transport failures still propagate.
                let config: NativeX11?
                do { config = try NativeX11() }
                catch {
                    config = nil
                    emit(.x11Unavailable(error.localizedDescription))
                }
                if let config {
                    _ = try retry("Request X11 forwarding") {
                        ssh_channel_request_x11(channel, 0, NativeX11.method, config.token, config.screen)
                    }
                    forwards.enableX11(config)
                }
            }
            _ = try retry("Request shell") { ssh_channel_request_shell(channel) }
        }
        let incoming = String(cString: ssh_get_cipher_in(session))
        let outgoing = String(cString: ssh_get_cipher_out(session))
        let cipher = incoming == outgoing ? incoming : "↓ \(incoming) · ↑ \(outgoing)"
        let mac = Self.macDescription(
            incoming: incoming, outgoing: outgoing,
            received: ssh_get_hmac_in(session).map { String(cString: $0) },
            sent: ssh_get_hmac_out(session).map { String(cString: $0) }
        )
        guard let event = ssh_event_new() else { throw failure("Cannot allocate SSH event loop") }
        defer { ssh_event_free(event) }
        guard ssh_event_add_session(event, session) == SSH_OK else { throw failure("Cannot monitor SSH session") }
        defer { ssh_event_remove_session(event, session) }
        let counter = ssh_counter.allocate(capacity: 1)
        counter.initialize(to: ssh_counter_struct())
        ssh_set_counters(session, nil, counter)
        defer {
            ssh_set_counters(session, nil, nil)
            counter.deinitialize(count: 1)
            counter.deallocate()
        }
        var packets: UInt64 = 0
        var lastInbound = SuspendingClock.now
        // The target measures the whole SSH path. The bastion only needs idle keepalives.
        var probe = isBastion ? lastInbound.advanced(by: .seconds(30)) : lastInbound
        var validSince = lastInbound
        var keepaliveConfirmed = false
        var lastReply: SuspendingClock.Instant?
        var sample = lastInbound
        emit(.ready(cipher: cipher, mac: mac, kex: String(cString: ssh_get_kex_algo(session)), server: server, authentication: authentication))
        while true {
            try check()
            let rc = ssh_event_dopoll(event, 0)
            let progress = try autoreleasepool { () throws -> Bool in
                let activity = try pump()
                return forwards.pump(session, read: read, write: write) || activity
            }
            guard rc != SSH_ERROR, ssh_is_connected(session) != 0 else { throw failure("SSH disconnected") }
            let now = SuspendingClock.now
            lock.lock(); let woke = wakeRequested; wakeRequested = false; lock.unlock()
            if counter.pointee.in_packets != packets || woke {
                packets = counter.pointee.in_packets
                lastInbound = now
                if isBastion { probe = now.advanced(by: .seconds(30)) }
                if woke {
                    sample = now
                    probe = now
                    validSince = now
                    lastReply = nil
                    if !isBastion { emit(.roundTrip(nil)) }
                }
            }
            // Some SSH servers silently ignore global requests. Until this peer
            // has answered one, rely on socket/channel failures, including TCP keepalive.
            if keepaliveConfirmed && now - lastInbound >= .seconds(60) {
                throw MutyError("SSH keepalive timed out.")
            }
            let submitted = lock.withLock { defer { changes.removeAll() }; return changes }
            let due = now >= probe
            let probing = try forwards.control(session, submitted, probe: due) { start, elapsed in
                keepaliveConfirmed = true
                lastInbound = now
                guard !isBastion, start >= validSince, elapsed < .seconds(15) else { return }
                let parts = elapsed.components
                let ms = Int(parts.seconds * 1000 + (parts.attoseconds + 500_000_000_000_000) / 1_000_000_000_000_000)
                lastReply = now
                emit(.roundTrip(max(1, ms)))
            }
            if probing && due {
                probe = now.advanced(by: .seconds(isBastion ? 10 : 5))
            }
            if let reply = lastReply, now - reply >= .seconds(15) {
                lastReply = nil
                emit(.roundTrip(nil))
            }
            if jump == nil && now >= sample {
                sample = now.advanced(by: .seconds(1))
                var info = tcp_connection_info()
                if muty_tcp_info(session, &info) == 0 {
                    emit(.traffic(rx: info.tcpi_rxbytes, tx: info.tcpi_txbytes))
                }
            }
            if !progress { try wait(links.flatMap { $0.descriptors } + forwards.descriptors) }
        }
    }

    private func pump() throws -> Bool {
        lock.lock()
        let requests = pending
        pending.removeAll()
        if resizing == nil { resizing = size; size = nil }
        let bytes = input.prefix(32768)
        let canRead = outstanding < 512 * 1024 && outstandingChunks < 128
        lock.unlock()

        var progress = false
        if let shell {
            if let (cols, rows) = resizing {
                let rc = ssh_channel_change_pty_size(shell, cols, rows)
                if rc == SSH_ERROR { throw failure("Cannot resize PTY") }
                if rc == SSH_OK { resizing = nil; progress = true }
            }
            let n = try write(bytes, to: shell)
            if n > 0 {
                lock.lock(); input.removeFirst(n); lock.unlock()
                progress = true
            }
            if canRead {
                var received = false
                for stream: Int32 in [0, 1] {
                    let chunk = try read(shell, stream: stream)
                    guard !chunk.isEmpty else { continue }
                    received = true
                    lock.lock(); outstanding += chunk.count; outstandingChunks += 1; lock.unlock()
                    emit(.output(chunk, self))
                }
                progress = progress || received
                if !received && (ssh_channel_is_eof(shell) != 0 || ssh_channel_is_closed(shell) != 0) {
                    // A broken transport can close the channel before the outer poll check.
                    if ssh_is_connected(session) == 0 {
                        var code = UInt32.max
                        guard ssh_channel_get_exit_state(shell, &code, nil, nil) == SSH_OK, code <= 255 else {
                            throw failure("SSH disconnected")
                        }
                    }
                    // The browser may need another channel to remove staged files.
                    ssh_channel_free(shell)
                    self.shell = nil
                    emit(.ended(nil))
                }
            }
        }
        for request in requests {
            guard links.count < 16, let channel = ssh_channel_new(session) else {
                request.exit?.ready.signal()
                continue
            }
            links.append(Link(request, channel))
        }
        for link in links {
            do {
                if try pump(link) { progress = true }
            } catch {
                link.finish()
            }
        }
        links.removeAll { $0.done }
        return progress
    }

    private func write(_ data: Data, to channel: ssh_channel) throws -> Int {
        let count = min(data.count, Int(ssh_channel_window_size(channel)), 32768)
        guard count > 0, ssh_get_poll_flags(session) & SSH_WRITE_PENDING == 0 else { return 0 }
        let rc = data.withUnsafeBytes { ssh_channel_write(channel, $0.baseAddress, UInt32(count)) }
        if rc == SSH_AGAIN { return 0 }
        guard rc >= 0 else { throw failure("SSH write failed") }
        return Int(rc)
    }

    private func read(_ channel: ssh_channel, stream: Int32) throws -> [UInt8] {
        let available = ssh_channel_poll(channel, stream)
        if available == 0 || available == SSH_EOF || available == SSH_AGAIN { return [] }
        guard available > 0 else { throw failure("Cannot poll SSH channel") }
        var buffer = [UInt8](repeating: 0, count: min(32768, Int(available)))
        let n = ssh_channel_read_nonblocking(channel, &buffer, UInt32(buffer.count), stream)
        if n == SSH_AGAIN || n == SSH_EOF || n == 0 { return [] }
        guard n > 0 else { throw failure("SSH read failed") }
        return Array(buffer.prefix(Int(n)))
    }

    // The blocking ends belong exclusively to an existing SFTP worker. Each
    // stream has a bounded kernel buffer and one additional chunk in flight.
    final class Stream: @unchecked Sendable {
        let input: FileHandle
        let output: FileHandle
        let diagnostics: FileHandle
        fileprivate let cancellation = Cancellation()
        fileprivate init(_ handles: [FileHandle]) {
            input = handles[0]; output = handles[1]; diagnostics = handles[2]
        }
        func cancel() {
            cancellation.stop()
            for handle in [input, output, diagnostics] { _ = shutdown(handle.fileDescriptor, SHUT_RDWR) }
        }
    }

    // A one-shot exec has no streaming consumer. Drain output on the owner
    // thread and publish the status only after remote close.
    private final class Exit {
        let ready = DispatchSemaphore(value: 0)
        var status: Int32?
        var diagnostics = Data()
    }

    func execute(_ command: String, tty: Bool, password: String?, timeout: Int,
                 checkCancellation: () throws -> Void) throws -> (Int32, Bool) {
        try checkCancellation()
        let result = Exit()
        let stream = try open(command: command, tty: tty, exit: result)
        defer { stream.cancel() }
        if let password { try stream.input.write(contentsOf: Data((password + "\n").utf8)) }
        let deadline = SuspendingClock.now.advanced(by: .seconds(timeout))
        while result.ready.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            try checkCancellation()
            try check()
            guard SuspendingClock.now < deadline else { throw MutyError("SSH exec timed out. Check the server.") }
        }
        try checkCancellation()
        guard let status = result.status else { throw MutyError("SSH exec ended without an exit status.") }
        return (status, String(decoding: result.diagnostics, as: UTF8.self).contains("must have a tty"))
    }

    fileprivate final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func stop() { lock.withLock { stopped = true } }
        var cancelled: Bool { lock.withLock { stopped } }
    }

    private struct Request {
        let cancellation: Cancellation
        let exit: Exit?
        let sockets: [FileHandle]
        let command: String?
        let tty: Bool
    }

    func open(command: String? = nil, tty: Bool = false) throws -> Stream {
        try open(command: command, tty: tty, exit: nil)
    }

    private func open(command: String?, tty: Bool, exit: Exit?) throws -> Stream {
        var worker: [FileHandle] = [], owner: [FileHandle] = []
        for _ in 0..<3 {
            let pair = try Self.pair()
            worker.append(FileHandle(fileDescriptor: pair[0], closeOnDealloc: true))
            owner.append(FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
            guard fcntl(pair[0], F_SETFL, 0) == 0 else { throw POSIXError(.EIO) }
        }
        lock.lock()
        guard !stopped, pending.count < 16 else { lock.unlock(); throw MutyError("SSH session unavailable.") }
        let stream = Stream(worker)
        pending.append(Request(cancellation: stream.cancellation, exit: exit, sockets: owner, command: command, tty: tty))
        lock.unlock()
        signal()
        return stream
    }

    private final class Link {
        enum Phase { case opening, pty, request, ready }
        var phase = Phase.opening
        var done = false
        let request: Request
        let channel: ssh_channel
        var inbound = Data()
        var writeDeadline: SuspendingClock.Instant?
        var outbound = [Data(), Data()]
        let deadline = SuspendingClock.now.advanced(by: .seconds(20))

        init(_ request: Request, _ channel: ssh_channel) {
            self.request = request; self.channel = channel
        }

        var descriptors: [pollfd] {
            var result: [pollfd] = []
            if phase == .ready && inbound.isEmpty {
                result.append(pollfd(fd: request.sockets[0].fileDescriptor, events: Int16(POLLIN), revents: 0))
            }
            for i in 0...1 where !outbound[i].isEmpty {
                result.append(pollfd(fd: request.sockets[i + 1].fileDescriptor, events: Int16(POLLOUT), revents: 0))
            }
            return result
        }

        func finish() {
            guard !done else { return }
            done = true
            request.exit?.ready.signal()
            for handle in request.sockets { try? handle.close() }
            ssh_channel_free(channel)
        }
    }

    private func pump(_ link: Link) throws -> Bool {
        if link.request.cancellation.cancelled { link.finish(); return true }
        let channel = link.channel
        var progress = false
        let fd = link.request.sockets[0].fileDescriptor
        var byte: UInt8 = 0
        let waiting = recv(fd, &byte, 1, MSG_PEEK)
        if waiting == 0 || (waiting < 0 && errno != EAGAIN && errno != EINTR) {
            link.finish()
            return true
        }
        if link.phase != .ready {
            guard SuspendingClock.now < link.deadline else { throw POSIXError(.ETIMEDOUT) }
            let rc: Int32
            switch link.phase {
            case .opening:
                rc = ssh_channel_open_session(channel)
                if rc == SSH_OK { link.phase = link.request.tty ? .pty : .request }
            case .pty:
                rc = ssh_channel_request_pty_size(channel, "xterm-256color", 80, 24)
                if rc == SSH_OK { link.phase = .request }
            case .request:
                if let command = link.request.command { rc = ssh_channel_request_exec(channel, command) }
                else { rc = ssh_channel_request_subsystem(channel, "sftp") }
                if rc == SSH_OK { link.phase = .ready }
            case .ready: return false
            }
            if rc == SSH_ERROR { throw failure("Open SFTP channel") }
            return rc == SSH_OK
        }
        if waiting > 0 && link.inbound.isEmpty {
            var buffer = [UInt8](repeating: 0, count: 32768)
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 { link.inbound = Data(buffer.prefix(n)) }
            else if n == 0 || (errno != EAGAIN && errno != EINTR) { link.finish(); return true }
        }
        let n = try write(link.inbound, to: channel)
        if n > 0 {
            link.inbound.removeFirst(n)
            link.writeDeadline = nil
            progress = true
        } else if !link.inbound.isEmpty {
            let deadline = link.writeDeadline ?? SuspendingClock.now.advanced(by: .seconds(30))
            guard SuspendingClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            link.writeDeadline = deadline
        }
        for i in 0...1 {
            if link.outbound[i].isEmpty {
                let bytes = try read(channel, stream: Int32(i))
                if !bytes.isEmpty {
                    progress = true
                    if let exit = link.request.exit {
                        if i == 1 { exit.diagnostics.append(contentsOf: bytes.prefix(4096 - exit.diagnostics.count)) }
                    } else if i == 0 || link.request.command != nil {
                        link.outbound[i] = Data(bytes)
                    }
                }
            }
            guard !link.outbound[i].isEmpty else { continue }
            let sent = link.outbound[i].withUnsafeBytes {
                Darwin.write(link.request.sockets[i + 1].fileDescriptor, $0.baseAddress, $0.count)
            }
            if sent > 0 { link.outbound[i].removeFirst(sent); progress = true }
            else if sent < 0 && errno != EINTR && errno != EAGAIN { throw POSIXError(.EPIPE) }
        }
        if !progress, link.outbound.allSatisfy(\.isEmpty),
           ssh_channel_is_eof(channel) != 0 || ssh_channel_is_closed(channel) != 0 {
            if let exit = link.request.exit {
                guard ssh_channel_is_closed(channel) != 0 else { return false }
                var code = UInt32.max
                if ssh_channel_get_exit_state(channel, &code, nil, nil) == SSH_OK, code <= 255 {
                    exit.status = Int32(code)
                }
            }
            link.finish()
            return true
        }
        return progress
    }
}
