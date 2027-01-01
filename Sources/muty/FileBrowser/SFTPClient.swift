import Foundation
import Darwin

private extension FileHandle {
    // One queue task can span an entire transfer. Drain temporary NSData objects per read.
    func readTransferChunk(upToCount count: Int) throws -> Data? {
        try autoreleasepool { try read(upToCount: count) }
    }
}

private struct LocalCopyFailure: LocalizedError {
    let path: String
    let step: String
    let cause: NSError

    var summary: String { "“\((path as NSString).lastPathComponent)” — \(step)." }
    var details: String { "\(path)\n\(cause.localizedDescription) [\(cause.domain) \(cause.code)]" }
    var errorDescription: String? { summary + "\n" + details }
}

struct LocalCopyCleanupError: LocalizedError {
    let path: String
    let cause: Error
    var leftAtDestination = false
    var errorDescription: String? {
        let failure = cause as? LocalCopyFailure
        let reason = failure?.summary ?? (cause is CancellationError ? "Copy cancelled." : "Copy failed.")
        let action = leftAtDestination
            ? "Check the incomplete copy before retrying."
            : "Could not remove the temporary copy."
        var details = failure?.details ?? cause.localizedDescription
        if failure?.path != path { details += "\n" + path }
        return reason + " " + action + "\n" + details
    }
}

struct UnverifiedRemoteSave: LocalizedError {
    let acknowledged: Bool
    var errorDescription: String? {
        let status = acknowledged ? "The server confirmed the save, but verification failed." : "The server did not confirm the save."
        return status + " Check the remote file before retrying. Your draft is still available."
    }
}

struct SFTPStatus: LocalizedError {
    let code: UInt32
    let message: String
    var errorDescription: String? { message.isEmpty ? "SFTP error \(code)." : message }
}
struct LocalFileIdentity: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int
}

struct SFTPAttributes: Equatable {
    var size: UInt64?
    var permissions: UInt32?
    var owner: UInt32?
    var group: UInt32?
    var modified: Date?
    var localIdentity: LocalFileIdentity? = nil
    var isDirectory: Bool { permissions.map { $0 & 0o170000 == 0o040000 } ?? false }
    var isSymlink: Bool { permissions.map { $0 & 0o170000 == 0o120000 } ?? false }
    var isRegular: Bool { permissions.map { $0 & 0o170000 == 0o100000 } ?? false }
}
struct BrowserFile: Identifiable, Hashable, Sendable {
    var id: String { Self.selectionID(path) }

    // Swift String equality folds canonically equivalent filenames. NUL cannot occur in a path.
    static func selectionID(_ path: String) -> String {
        if path.utf8.allSatisfy({ $0 < 128 }) { return path }
        return "\0" + Data(path.utf8).base64EncodedString()
    }
    let name: String
    let path: String
    var isDirectory: Bool
    var isSymlink: Bool
    var size: UInt64?
    var modified: Date?
    var localIdentity: LocalFileIdentity? = nil
    var ownerName: String? = nil
    var groupName: String? = nil
    var permissions: UInt32? = nil
    var owner: UInt32? = nil
    var group: UInt32? = nil
    var linkCount: UInt64? = nil
    var listingDate: String? = nil
    // Presentation only. Transfers and mutations must still see the link itself.
    var linkTarget: LinkTarget? = nil
    var moveLinkTarget: Data? = nil

    var sortSize: UInt64 { size ?? 0 }
    var sortModified: Date { modified ?? .distantPast }
    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
    static func join(_ directory: String, _ name: String) throws -> String {
        guard validName(name) else { throw MutyError("Invalid filename.") }
        return (directory == "/" ? "/" : directory + "/") + name
    }
    static func sorted(_ values: [Self]) -> [Self] {
        values.sorted { $0.displaysAsFolder != $1.displaysAsFolder ? $0.displaysAsFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

private struct SFTPPacket {
    var data = Data()
    mutating func byte(_ v: UInt8) { data.append(v) }
    mutating func u32(_ v: UInt32) { var n = v.bigEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { var n = v.bigEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
    mutating func string(_ value: Data) { u32(UInt32(value.count)); data.append(value) }
    mutating func string(_ value: String) { string(Data(value.utf8)) }
}
private struct SFTPReader {
    let data: Data
    var offset = 0
    var remaining: Int { data.count - offset }
    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw MutyError("Malformed SFTP response.") }
        defer { offset += count }; return data.subdata(in: offset..<(offset + count))
    }
    mutating func byte() throws -> UInt8 { try bytes(1)[0] }
    mutating func u32() throws -> UInt32 { try bytes(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() throws -> UInt64 { try bytes(8).reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func string() throws -> Data { let count = try u32(); return try bytes(Int(count)) }
    mutating func text() throws -> String {
        guard let value = String(data: try string(), encoding: .utf8), !value.contains("\0") else { throw MutyError("SFTP returned a non-UTF-8 name or invalid text.") }
        return value
    }
    mutating func attributes() throws -> SFTPAttributes {
        let flags = try u32()
        guard flags & ~UInt32(0x8000000f) == 0 else { throw MutyError("Unsupported SFTP attributes.") }
        var value = SFTPAttributes()
        if flags & 1 != 0 { value.size = try u64() }
        if flags & 2 != 0 { value.owner = try u32(); value.group = try u32() }
        if flags & 4 != 0 { value.permissions = try u32() }
        if flags & 8 != 0 { _ = try u32(); value.modified = Date(timeIntervalSince1970: TimeInterval(try u32())) }
        if flags & 0x80000000 != 0 {
            let count = try u32(); guard count <= 10000 else { throw MutyError("Too many SFTP attributes.") }
            for _ in 0..<count { _ = try string(); _ = try string() }
        }
        return value
    }
}

// The serial queue owns all protocol/handle state. The lock protects cancellation
// and the lifetime of the process or native channel used to interrupt blocked I/O.
final class SFTPClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "muty.sftp.channel", qos: .userInitiated)
    private let lock = NSCondition()
    let localFilesystem: Bool
    private let executable: URL?
    private let arguments: [String]
    private let sudoPassword: ((Bool) -> String?)?
    private let sudoReadyMarker: String
    private let sudoPTYArguments: [String]?
    private var usingSudoPTY = false
    private(set) weak var driver: LibSSHDriver?
    private var stream: LibSSHDriver.Stream?
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var initiated = false
    private var serial: UInt32 = 0
    private var paused = false
    private var cancelled = false
    private var closed = false
    private var busy = false
    private var generation = UUID()
    private var supportsStatVFS = false
    private var posixRename = false
    private var copyData = false
    private var linkTargetFirst: Bool?
    private(set) var omittedMetadata = false
    private var pendingCleanup: [(String, Bool, String?)] = []
    init(localFilesystem: Bool = false, executable: URL? = nil, arguments: [String], driver: LibSSHDriver? = nil, sudoPTYArguments: [String]? = nil, sudoReadyMarker: String = "R", sudoPassword: ((Bool) -> String?)? = nil) {
        self.localFilesystem = localFilesystem
        self.driver = driver
        self.sudoPTYArguments = sudoPTYArguments
        self.sudoPassword = sudoPassword
        self.sudoReadyMarker = sudoReadyMarker
        self.executable = executable; self.arguments = arguments
    }
    func independentChannel() -> SFTPClient {
        SFTPClient(localFilesystem: localFilesystem, executable: executable, arguments: arguments, driver: driver, sudoPTYArguments: sudoPTYArguments, sudoReadyMarker: sudoReadyMarker, sudoPassword: sudoPassword)
    }

    func linkLookupChannel(cachedPassword: String?) -> SFTPClient {
        guard sudoPassword != nil else { return independentChannel() }
        return SFTPClient(arguments: arguments, driver: driver, sudoPTYArguments: sudoPTYArguments,
                          sudoReadyMarker: sudoReadyMarker, sudoPassword: { rejected in
            rejected ? nil : cachedPassword
        })
    }

    func perform<T>(existingChannelOnly: Bool = false, _ action: @escaping (SFTPClient) throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); let submitted = generation; lock.unlock()
            queue.async { [self] in
                lock.lock()
                cancelled = submitted != generation
                busy = true
                lock.unlock()
                do {
                    try checkCancellation()
                    if existingChannelOnly {
                        guard initiated else { throw CancellationError() }
                    } else {
                        try connect()
                        try cleanup()
                    }
                    let result = try action(self)
                    lock.lock(); busy = false; lock.unlock()
                    continuation.resume(returning: result)
                } catch {
                    disconnectProcess()
                    lock.lock(); let wasCancelled = cancelled || closed; busy = false; lock.unlock()
                    continuation.resume(throwing: wasCancelled && !(error is LocalCopyCleanupError) && !(error is UnverifiedRemoteSave) ? CancellationError() : error)
                }
            }
        }
    }
    func cancel() {
        lock.lock(); generation = UUID(); cancelled = true; paused = false; lock.broadcast(); let token = generation; lock.unlock()
        // Healthy transfers stop cooperatively and remove their staged files.
        // A stalled network read gets its own mux client killed, never the master.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.busy && self.cancelled && self.generation == token { self.stream?.cancel() }
            let pid = self.busy && self.cancelled && self.generation == token ? self.process?.processIdentifier : nil
            self.lock.unlock()
            if let pid, pid > 0 { _ = kill(pid, SIGKILL) }
        }
    }
    func shutdown() {
        lock.lock(); closed = true; cancelled = true; paused = false; lock.broadcast(); stream?.cancel(); let pid = process?.processIdentifier; lock.unlock()
        if let pid, pid > 0 { _ = kill(pid, SIGTERM) }
        queue.async { [self] in disconnectProcess() }
    }
    @discardableResult
    func closeAndCleanStagedFiles(cleanupPassword: String? = nil) async -> [String] {
        shutdown()
        return await cleanStagedFiles(cleanupPassword: cleanupPassword)
    }

    func finishLocalShutdown() async -> Bool {
        shutdown()
        let drained = DispatchGroup()
        drained.enter()
        queue.async { drained.leave() }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: drained.wait(timeout: .now() + 3) == .success)
            }
        }
    }

    func cleanStagedFiles(cleanupPassword: String? = nil, whileConnected: Bool = false) async -> [String] {
        let paths = await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: pendingCleanup) }
        }
        guard !paths.isEmpty else { return [] }

        // The upload channel may have outstanding replies from cancellation.
        // Keep the SSH master alive and use a separate SFTP channel for cleanup.
        let cleaner: SFTPClient
        if sudoPassword != nil {
            let password = cleanupPassword
            cleaner = SFTPClient(localFilesystem: localFilesystem, executable: executable, arguments: arguments, driver: driver, sudoPTYArguments: sudoPTYArguments, sudoReadyMarker: sudoReadyMarker, sudoPassword: { rejected in rejected ? nil : password })
        } else { cleaner = independentChannel() }
        let timeout = DispatchWorkItem { cleaner.shutdown() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (whileConnected ? 120 : 3), execute: timeout)
        defer { timeout.cancel(); cleaner.shutdown() }
        let remaining = try? await withTaskCancellationHandler {
            try await cleaner.perform { client in
                var remaining: [String] = []
                for (path, directory, link) in paths.reversed() {
                    do {
                        try client.checkCancellation()
                        try client.removeStagedItem(path, directory: directory, link: link)
                    } catch let error as SFTPStatus where error.code == 2 {
                        continue
                    } catch {
                        remaining.append(path)
                    }
                }
                return remaining
            }
        } onCancel: {
            cleaner.shutdown()
        }
        let failures = remaining ?? paths.map { $0.0 }
        let removed = Set(paths.map { $0.0 }).subtracting(failures)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                pendingCleanup.removeAll { removed.contains($0.0) }
                continuation.resume()
            }
        }
        return failures
    }
    deinit { if let process, process.isRunning { process.terminate() } }
    func setPaused(_ value: Bool) {
        lock.lock()
        paused = value
        if !value { lock.broadcast() }
        lock.unlock()
    }
    // A mounted share in the local SFTP pane must never be routed through SSH.
    private weak var cancellationOwner: SFTPClient?

    func localTransferClient() -> SFTPClient {
        if localFilesystem { return self }
        let local = SFTPClient(localFilesystem: true, arguments: [])
        local.cancellationOwner = self
        return local
    }

    func checkCancellation() throws {
        try cancellationOwner?.checkCancellation()
        lock.lock()
        while paused && !cancelled && !closed { lock.wait() }
        let stop = cancelled || closed
        lock.unlock()
        if stop { throw CancellationError() }
    }
    private func connect() throws {
        if localFilesystem { return }
        if initiated { return }
        do { try connectProcess() }
        catch {
            let message = error.localizedDescription
            guard !usingSudoPTY, sudoPTYArguments != nil,
                  message.contains("must have a tty") || message.contains("must have a terminal") else { throw error }
            disconnectProcess()
            try checkCancellation()
            usingSudoPTY = true
            try connectProcess()
        }
    }
    private func connectProcess() throws {
        try checkCancellation()
        if let driver {
            let args = usingSudoPTY ? sudoPTYArguments : arguments
            let stream = try driver.open(command: sudoPassword == nil ? nil : args?.last, tty: usingSudoPTY)
            lock.lock()
            if closed || cancelled { lock.unlock(); stream.cancel(); throw CancellationError() }
            self.stream = stream
            lock.unlock()
            input = stream.input
            output = stream.output
            if let sudoPassword { try authorizeSudo(diagnostics: stream.diagnostics, password: sudoPassword) }
        } else {
            try launchProcess()
        }
        try initializeProtocol()
    }
    private func launchProcess() throws {
        guard let executable else { throw MutyError("SFTP transport unavailable.") }
        let process = Process(), incoming = Pipe(), outgoing = Pipe(), diagnostics = Pipe()
        guard fcntl(incoming.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        process.executableURL = executable; process.arguments = usingSudoPTY ? sudoPTYArguments : arguments
        process.standardInput = incoming; process.standardOutput = outgoing; process.standardError = sudoPassword == nil ? FileHandle.nullDevice : diagnostics.fileHandleForWriting
        process.terminationHandler = { _ in }
        var environment = ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("MUTY_") || key.hasPrefix("SSH_ASKPASS") { environment.removeValue(forKey: key) }
        environment["SSH_ASKPASS_REQUIRE"] = "never"; process.environment = environment
        lock.lock()
        if closed || cancelled { lock.unlock(); throw CancellationError() }
        do { try process.run(); self.process = process; lock.unlock() }
        catch { lock.unlock(); throw error }
        input = incoming.fileHandleForWriting; output = outgoing.fileHandleForReading
        if let sudoPassword { try authorizeSudo(diagnostics: diagnostics.fileHandleForReading, password: sudoPassword) }
    }
    private func initializeProtocol() throws {
        var packet = SFTPPacket(); packet.byte(1); packet.u32(3); try send(packet)
        var response = try receive()
        guard try response.byte() == 2, try response.u32() == 3 else { throw MutyError("This server does not support SFTP v3.") }
        while response.remaining > 0 {
            let name = try response.text(), version = try response.string()
            if name == "statvfs@openssh.com" && version == Data("2".utf8) { supportsStatVFS = true }
            if name == "posix-rename@openssh.com" && version == Data("1".utf8) { posixRename = true }
            if name == "copy-data" && version == Data("1".utf8) { copyData = true }
        }
        initiated = true
    }
    // The PTY carries both sudo prompts and the ready marker. SFTP starts only
    // after the privileged wrapper has put the terminal back into raw mode.
    private func authorizeSudo(diagnostics: FileHandle, password: (Bool) -> String?) throws {
        guard let output, let input else { throw MutyError("SFTP channel is closed.") }
        let prompt = Data("MUTY_SUDO_PASSWORD:".utf8)
        let marker = Data(sudoReadyMarker.utf8)
        var terminalText = Data()
        var diagnosticText = Data()
        var diagnosticsOpen = true
        var attempts = 0
        var deadline = ProcessInfo.processInfo.systemUptime + 30

        func answerPrompt(in text: inout Data) throws {
            guard text.range(of: prompt) != nil else { return }
            attempts += 1
            guard attempts <= 3 else { throw MutyError("sudo authentication failed.") }
            guard let secret = password(attempts > 1) else { throw CancellationError() }
            try checkCancellation()
            guard !secret.contains("\n"), !secret.contains("\r") else { throw MutyError("The sudo password cannot contain a newline.") }
            try input.write(contentsOf: Data((secret + "\n").utf8))
            text.removeAll(keepingCapacity: true)
            deadline = ProcessInfo.processInfo.systemUptime + 30
        }

        while true {
            try checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw MutyError("Timed out starting SFTP through sudo.") }
            var descriptors = [pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0),
                               pollfd(fd: diagnosticsOpen ? diagnostics.fileDescriptor : -1, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&descriptors, 2, 250)
            if ready < 0 { if errno == EINTR { continue }; throw MutyError("Could not read sudo response.") }
            if descriptors[1].revents != 0 {
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.read(diagnostics.fileDescriptor, &bytes, bytes.count)
                if count < 0 { if errno == EINTR { continue }; throw MutyError("Could not read sudo diagnostics.") }
                if count == 0 { diagnosticsOpen = false }
                else {
                    diagnosticText.append(contentsOf: bytes.prefix(count))
                    try answerPrompt(in: &diagnosticText)
                }
            }
            if descriptors[0].revents != 0 {
                // Read through exactly the marker so no protocol bytes can be consumed.
                guard let byte = try output.readTransferChunk(upToCount: 1), !byte.isEmpty else {
                    let message = String(decoding: terminalText + diagnosticText, as: UTF8.self)
                    throw MutyError("Could not start SFTP as root. Check sudo permissions and the external sftp-server. " + String(message.suffix(1000)))
                }
                terminalText.append(byte)
                if terminalText.suffix(marker.count) == marker { return }
                try answerPrompt(in: &terminalText)
            }
            guard terminalText.count + diagnosticText.count <= 8192 else {
                throw MutyError("Unexpected response while starting sudo.")
            }
        }
    }
    private func disconnectProcess() {
        lock.lock(); let process = self.process; self.process = nil; stream?.cancel(); stream = nil; lock.unlock()
        if let process, process.isRunning { process.terminate() }
        try? input?.close(); try? output?.close(); input = nil; output = nil; initiated = false; supportsStatVFS = false; posixRename = false; copyData = false; linkTargetFirst = nil
        if let process {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            // Foundation reaps via terminationHandler. waitUntilExit on this
            // dispatch worker can deadlock its task-notification run loop.
        }
    }
    private func readExactly(_ count: Int) throws -> Data {
        guard let output else { throw MutyError("SFTP channel is closed.") }
        var value = Data()
        var lastProgress = ProcessInfo.processInfo.systemUptime
        while value.count < count {
            try checkCancellation()
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 250)
            if ready < 0 {
                if errno == EINTR { continue }
                throw MutyError("Could not read the SFTP response.")
            }
            if ready == 0 {
                guard ProcessInfo.processInfo.systemUptime - lastProgress < 30 else {
                    throw MutyError("The SFTP server did not respond for 30 seconds. The operation may be partially completed; refresh the folder before retrying.")
                }
                continue
            }
            guard let next = try output.readTransferChunk(upToCount: count - value.count), !next.isEmpty else {
                throw MutyError("SFTP channel ended. The server may not provide SFTP, or the SSH connection ended.")
            }
            value.append(next)
            lastProgress = ProcessInfo.processInfo.systemUptime
        }
        return value
    }
    private func send(_ packet: SFTPPacket) throws {
        guard let input else { throw MutyError("SFTP channel is closed.") }
        var framed = SFTPPacket(); framed.u32(UInt32(packet.data.count)); framed.data.append(packet.data)
        try input.write(contentsOf: framed.data)
    }
    private func receive() throws -> SFTPReader {
        var length = SFTPReader(data: try readExactly(4)); let count = Int(try length.u32())
        guard (1...4_194_304).contains(count) else { throw MutyError("Invalid SFTP packet size.") }
        return SFTPReader(data: try readExactly(count))
    }
    private func request(_ type: UInt8, _ build: (inout SFTPPacket) -> Void) throws -> (UInt8, SFTPReader) {
        serial &+= 1
        var packet = SFTPPacket(); packet.byte(type); packet.u32(serial); build(&packet); try send(packet)
        var response = try receive(); let type = try response.byte()
        guard try response.u32() == serial else { throw MutyError("SFTP response ID mismatch.") }
        if type == 101 {
            let code = try response.u32(), message = try response.text(); _ = try response.string()
            if code != 0 { throw SFTPStatus(code: code, message: message) }
        }
        return (type, response)
    }
    // Only the protocol queue calls this method. Drain ordinary failures before
    // returning so the next request cannot consume another operation's reply.
    private func pipeline(_ requests: [(UInt8, SFTPPacket)], tolerateStatFailures: Bool = false,
                          response: (Int, UInt8, inout SFTPReader) throws -> Void) throws {
        guard requests.count <= 32 else { throw MutyError("SFTP request window exceeded.") }
        // Long path requests and REALPATH replies must fit the pipe window.
        // WRITE bodies are large, but their replies contain only status.
        let controlBytes = requests.reduce(0) { $0 + ($1.0 == 6 ? 128 : $1.1.data.count + 9) }
        if controlBytes > 8192 && requests.count > 1 {
            let middle = requests.count / 2
            try pipeline(Array(requests[..<middle]), tolerateStatFailures: tolerateStatFailures, response: response)
            try pipeline(Array(requests[middle...]), tolerateStatFailures: tolerateStatFailures) { index, kind, reply in
                try response(index + middle, kind, &reply)
            }
            return
        }
        var pending: [UInt32: Int] = [:]
        var firstFailure: Error?
        do {
            for (index, request) in requests.enumerated() {
                try checkCancellation()
                serial &+= 1
                var packet = SFTPPacket()
                packet.byte(request.0); packet.u32(serial)
                packet.data.append(request.1.data)
                try send(packet)
                pending[serial] = index
            }
            while !pending.isEmpty {
                var reply = try receive()
                let kind = try reply.byte()
                let id = try reply.u32()
                guard let index = pending.removeValue(forKey: id) else {
                    throw MutyError("Unexpected SFTP response ID.")
                }
                do {
                    if kind == 101 {
                        let code = try reply.u32()
                        let message = try reply.text()
                        _ = try reply.string()
                        if tolerateStatFailures && requests[index].0 == 17 && code != 0 { continue }
                        if code != 0 { throw SFTPStatus(code: code, message: message) }
                    }
                    try response(index, kind, &reply)
                } catch {
                    if firstFailure == nil { firstFailure = error }
                }
            }
        } catch {
            // Cancellation, framing and I/O errors can leave replies outstanding.
            // Invalidate the channel before handle/temporary-file cleanup runs.
            disconnectProcess()
            throw error
        }
        if let firstFailure { throw firstFailure }
    }
    private func handle(_ type: UInt8, _ build: (inout SFTPPacket) -> Void) throws -> Data {
        var (kind, value) = try request(type, build)
        guard kind == 102 else { throw MutyError("Invalid SFTP handle response.") }
        return try value.string()
    }
    private func status(_ type: UInt8, _ build: (inout SFTPPacket) -> Void) throws {
        guard try request(type, build).0 == 101 else { throw MutyError("Invalid SFTP status response.") }
    }
    private func handleAttributes(_ handle: Data) throws -> SFTPAttributes {
        var (kind, reply) = try request(8) { $0.string(handle) }
        guard kind == 105 else { throw MutyError("Invalid SFTP handle attributes.") }
        return try reply.attributes()
    }
    private func close(_ handle: Data) throws { try status(4) { $0.string(handle) } }
    func linkDestination(_ path: String) throws -> String {
        if localFilesystem { return try FileManager.default.destinationOfSymbolicLink(atPath: path) }
        var (kind, reply) = try request(19) { $0.string(path) } // SSH_FXP_READLINK
        guard kind == 104, try reply.u32() == 1 else { throw MutyError("Invalid SFTP link response.") }
        return try reply.text()
    }

    // SFTP v3 servers disagree on SYMLINK argument order. Probe with two
    // disposable paths so a server can never interpret the user's target as a new name.
    private func targetFirst(in parent: String) throws -> Bool {
        if let linkTargetFirst { return linkTargetFirst }
        let a = try BrowserFile.join(parent, ".muty-link-" + UUID().uuidString)
        let b = try BrowserFile.join(parent, ".muty-link-" + UUID().uuidString)
        pendingCleanup.append((a, false, b))
        pendingCleanup.append((b, false, a))
        do { try status(20) { $0.string(a); $0.string(b) } }
        catch let status as SFTPStatus {
            forgetTemporary(a); forgetTemporary(b)
            throw status
        }
        let first = try attributes(b)?.isSymlink == true
        let path = first ? b : a
        guard try linkDestination(path).utf8.elementsEqual((first ? a : b).utf8) else {
            throw MutyError("Cannot determine the server’s symbolic link argument order.")
        }
        forgetTemporary(first ? a : b)
        try removeStagedItem(path, directory: false, link: first ? a : b)
        forgetTemporary(path)
        linkTargetFirst = first
        return first
    }

    private func stageLink(_ target: String, at path: String) throws {
        do {
            try validateDirectoryAncestors(path)
            let first = try targetFirst(in: (path as NSString).deletingLastPathComponent)
            try trackStagedCreation(path, directory: false, link: target) {
                try status(20) { $0.string(first ? target : path); $0.string(first ? path : target) }
            }
            guard try linkDestination(path).utf8.elementsEqual(target.utf8) else {
                throw MutyError("The server changed the symbolic link target.")
            }
        } catch let failure as SFTPStatus {
            throw MutyError("Cannot create symbolic link “" + target + "” (SFTP " + String(failure.code) + "): " + failure.localizedDescription)
        }
    }

    private func downloadLink(_ source: String, to path: String) throws {
        let target = try linkDestination(source)
        guard symlink(target, path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func canonical(_ path: String) throws -> String {
        if localFilesystem {
            let expanded = path == "." ? FileManager.default.homeDirectoryForCurrentUser.path : NSString(string: path).expandingTildeInPath
            guard let resolved = realpath(expanded, nil) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { free(resolved) }; return String(cString: resolved)
        }
        try checkCancellation()
        var (kind, response) = try request(16) { $0.string(path) }
        guard kind == 104, try response.u32() == 1 else { throw MutyError("Invalid SFTP path response.") }
        let path = try response.text()
        guard path.hasPrefix("/"), !path.contains("\0") else { throw MutyError("Invalid server directory.") }
        return path == "/" ? path : path.trimmingCharacters(in: CharacterSet(charactersIn: "/" )).withLeadingSlash
    }
    static func localAttributes(_ path: String, followLinks: Bool = false) throws -> SFTPAttributes? {
        var info = stat()
        let result = followLinks ? stat(path, &info) : lstat(path, &info)
        if result != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return SFTPAttributes(size: UInt64(max(0, info.st_size)), permissions: UInt32(info.st_mode),
                              owner: info.st_uid, group: info.st_gid, modified: Date(timeIntervalSince1970: modified),
                              localIdentity: LocalFileIdentity(device: info.st_dev, inode: info.st_ino,
                                  birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec))
    }

    func attributes(_ path: String, followLinks: Bool = false) throws -> SFTPAttributes? {
        if localFilesystem { return try Self.localAttributes(path, followLinks: followLinks) }
        do {
            var (kind, response) = try request(followLinks ? 17 : 7) { $0.string(path) }
            guard kind == 105 else { throw MutyError("Invalid SFTP attributes response.") }
            return try response.attributes()
        } catch let error as SFTPStatus where error.code == 2 { return nil }
    }
    // Keep listing metadata and link identity intact.
    func resolvingLinks(in files: [BrowserFile]) throws -> [BrowserFile] {
        var result = files
        let links = files.indices.filter { files[$0].isSymlink }
        for start in stride(from: 0, to: links.count, by: 16) {
            try checkCancellation()
            let batch = links[start..<min(start + 16, links.count)]
            let requests = batch.map { index -> (UInt8, SFTPPacket) in
                var packet = SFTPPacket()
                packet.string(files[index].path)
                return (17, packet)
            }
            try pipeline(requests, tolerateStatFailures: true) { offset, kind, reply in
                guard kind == 105 else { throw MutyError("Invalid SFTP attributes response.") }
                let attrs = try reply.attributes()
                let index = links[start + offset]
                if attrs.isDirectory { result[index].linkTarget = .directory }
                else if attrs.isRegular { result[index].linkTarget = .file }
            }
        }
        return result
    }

    func list(_ path: String) throws -> [BrowserFile] {
        let listing = try listForBrowser(path)
        guard listing.skipped == 0 else {
            throw MutyError("This directory contains filenames that are not valid UTF-8.")
        }
        return localFilesystem ? listing.files : BrowserFile.sorted(listing.files)
    }

    typealias BrowserListing = (files: [BrowserFile], skipped: Int, available: UInt64?)

    func directoryListing(_ path: String) throws -> BrowserListing {
        let listing = try listForBrowser(path, resolveLocalLinks: localFilesystem)
        let files = localFilesystem ? listing.files : try resolvingLinks(in: listing.files)
        let available = localFilesystem ? Self.localAvailableBytes(path) : try remoteAvailableBytes(path)
        return (files, listing.skipped, available)
    }

    static func localAvailableBytes(_ path: String) -> UInt64? {
        var info = statfs()
        guard statfs(path, &info) == 0, info.f_bsize > 0 else { return nil }
        let bytes = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return bytes.overflow ? nil : bytes.partialValue
    }

    func remoteAvailableBytes(_ path: String) throws -> UInt64? {
        guard supportsStatVFS else { return nil }
        do {
            let (kind, reply) = try request(200) { $0.string("statvfs@openssh.com"); $0.string(path) }
            guard kind == 201, reply.remaining == 11 * 8 else { return nil }
            var fields = reply
            _ = try fields.u64() // f_bsize
            let fragmentSize = try fields.u64()
            _ = try fields.u64() // f_blocks
            _ = try fields.u64() // f_bfree includes reserved blocks
            let available = try fields.u64()
            let bytes = available.multipliedReportingOverflow(by: fragmentSize)
            return fragmentSize == 0 || bytes.overflow ? nil : bytes.partialValue
        } catch let status as SFTPStatus {
            if status.code == 8 { supportsStatVFS = false }
            return nil
        }
    }

    func listForBrowser(_ path: String, includeDotEntries: Bool = false, waitForClose: Bool = true, resolveLocalLinks: Bool = false) throws -> (files: [BrowserFile], skipped: Int) {
        if localFilesystem {
            let files = try FileManager.default.contentsOfDirectory(atPath: path).map { name in
                try checkCancellation()
                let item = try BrowserFile.join(path, name)
                guard let a = try attributes(item) else { throw POSIXError(.ENOENT) }
                let entry = BrowserFile(name: name, path: item, isDirectory: a.isDirectory, isSymlink: a.isSymlink, size: a.size, modified: a.modified, localIdentity: a.localIdentity)
                return resolveLocalLinks ? entry.resolvingLocalLink() : entry
            }
            return (BrowserFile.sorted(files), 0)
        }
        try checkCancellation()
        let directory = try handle(11) { $0.string(path) }
        let directoryProcess = process
        let directoryStream = stream
        defer {
            if waitForClose {
                try? close(directory)
            } else {
                queue.async { [self] in
                    guard initiated, process === directoryProcess, stream === directoryStream else { return }
                    do { try close(directory) }
                    catch { disconnectProcess() }
                }
            }
        }
        var files: [BrowserFile] = []
        var skipped = 0
        while true {
            try checkCancellation()
            do {
                var (kind, response) = try request(12) { $0.string(directory) }
                guard kind == 104 else { throw MutyError("Invalid SFTP directory response.") }
                let count = try response.u32()
                guard count > 0, count <= 100000, files.count + skipped + Int(count) <= 100000 else { throw MutyError("Directory is too large or invalid.") }
                for _ in 0..<count {
                    let nameBytes = try response.string(); let longName = try response.string(); let attrs = try response.attributes()
                    guard let name = String(data: nameBytes, encoding: .utf8) else { skipped += 1; continue }
                    let fields = String(data: longName, encoding: .utf8)?.split(whereSeparator: \.isWhitespace) ?? []
                    let hasUnixFormat = fields.count >= 9 && fields[0].count >= 10 && "-dlcbps".contains(fields[0].first ?? "?") && UInt64(fields[1]) != nil
                    let ownerName = hasUnixFormat ? String(fields[2]) : nil
                    let groupName = hasUnixFormat ? String(fields[3]) : nil
                    let dotEntry = name == "." || name == ".."
                    if dotEntry && !includeDotEntries { continue }
                    let file = dotEntry ? (path.hasSuffix("/") ? path : path + "/") + name : try BrowserFile.join(path, name)
                    files.append(BrowserFile(name: name, path: file, isDirectory: attrs.isDirectory,
                                             isSymlink: attrs.isSymlink, size: attrs.size, modified: attrs.modified,
                                             ownerName: ownerName, groupName: groupName,
                                             permissions: attrs.permissions, owner: attrs.owner, group: attrs.group,
                                             linkCount: hasUnixFormat ? UInt64(fields[1]) : nil,
                                             listingDate: hasUnixFormat ? fields[5...7].joined(separator: " ") : nil))
                }
            } catch let error as SFTPStatus where error.code == 1 { break }
        }
        return (files, skipped)
    }
    func mkdir(_ path: String) throws { if localFilesystem { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]); return }; try checkCancellation(); try status(14) { $0.string(path); $0.u32(4); $0.u32(0o700) } }
    func createFile(_ path: String) throws {
        if localFilesystem {
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }; Darwin.close(fd); return
        }
        try validateDirectoryAncestors(path)
        try close(openNewFile(path))
    }
    private func openNewFile(_ path: String) throws -> Data {
        try checkCancellation()
        return try handle(3) { $0.string(path); $0.u32(2 | 8 | 32); $0.u32(4); $0.u32(0o600) }
    }
    func remove(_ path: String, directory: Bool) throws {
        if localFilesystem {
            guard (directory ? rmdir(path) : unlink(path)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try status(directory ? 15 : 13) { $0.string(path) }
        }
    }
    private func matchesMoveSource(_ original: BrowserFile, _ current: SFTPAttributes) throws -> Bool {
        if original.isDirectory { return current.isDirectory && !current.isSymlink }
        guard original.size == current.size, original.modified == current.modified else { return false }
        if original.isSymlink {
            guard current.isSymlink else { return false }
            return try Data(linkDestination(original.path).utf8) == original.moveLinkTarget
        }
        return current.isRegular && !current.isSymlink
    }

    private func removeFiles(_ paths: [String], expected: [String: BrowserFile]?,
                             progress: (String) -> Void) throws {
        for start in stride(from: 0, to: paths.count, by: 32) {
            let batch = Array(paths[start..<min(start + 32, paths.count)])
            // The parent may have changed while recursive child removal ran.
            // Recheck immediately before each mutation window.
            try validateDirectoryAncestors(batch[0])
            if let expected {
                for (path, current) in zip(batch, try moveAttributes(batch)) {
                    guard let original = expected[path], original.path.utf8.elementsEqual(path.utf8),
                          try matchesMoveSource(original, current) else {
                        throw MutyError("The move source changed: " + path)
                    }
                }
            }
            if localFilesystem {
                for path in batch {
                    try checkCancellation()
                    try validateDirectoryAncestors(path)
                    try remove(path, directory: false)
                    progress(path)
                }
                continue
            }
            let requests: [(UInt8, SFTPPacket)] = batch.map { path in
                var packet = SFTPPacket(); packet.string(path)
                return (13, packet)
            }
            try pipeline(requests) { index, kind, _ in
                guard kind == 101 else { throw MutyError("Invalid SFTP removal response.") }
                progress(batch[index])
            }
        }
    }

    func removeTree(_ path: String, depth: Int = 0, expected: [String: BrowserFile]? = nil, confirmed: BrowserFile? = nil,
                    progress: (String) -> Void = { _ in }) throws {
        try checkCancellation()
        guard path.hasPrefix("/"), path != "/", depth <= 128 else { throw MutyError("Invalid path or excessive directory depth: " + path) }
        do {
            // Move reports files only after successful removal. Regular Delete also shows the current path.
            if expected == nil { progress(path) }
            try validateDirectoryAncestors(path)
            guard let attrs = try attributes(path), attrs.permissions != nil else { throw MutyError("Cannot determine file type") }
            if let confirmed {
                guard path == confirmed.path,
                      attrs.isSymlink == confirmed.isSymlink,
                      attrs.isDirectory == confirmed.isDirectory,
                      !localFilesystem || (confirmed.localIdentity != nil && attrs.localIdentity == confirmed.localIdentity),
                      confirmed.isDirectory || (attrs.size == confirmed.size && attrs.modified == confirmed.modified) else {
                    throw MutyError("The selected item changed. Refresh the directory and try again.")
                }
            }
            if let expected {
                guard let original = expected[path], original.path.utf8.elementsEqual(path.utf8),
                      try matchesMoveSource(original, attrs) else {
                    throw MutyError("The move source changed: " + path)
                }
            }
            if attrs.isDirectory && !attrs.isSymlink {
                guard try canonical(path) == path else { throw MutyError("Directory changed or became a symbolic link") }
                let entries = try list(path)
                if let expected, entries.contains(where: { expected[$0.path]?.path.utf8.elementsEqual($0.path.utf8) != true }) {
                    throw MutyError("New files appeared in the move source: " + path)
                }
                for entry in entries where entry.isDirectory && !entry.isSymlink {
                    try removeTree(entry.path, depth: depth + 1, expected: expected, progress: progress)
                }
                // REMOVE unlinks the entry itself, including symbolic links.
                let files = entries.filter { !$0.isDirectory || $0.isSymlink }.map(\.path)
                try removeFiles(files, expected: expected, progress: progress)
                if localFilesystem {
                    try validateDirectoryAncestors(path)
                    guard let current = try attributes(path), current.isDirectory, !current.isSymlink,
                          try canonical(path) == path else { throw MutyError("Directory changed during removal") }
                } else {
                    // Check the directory and its ancestors together before issuing RMDIR.
                    try validateRemoteDirectories(startingAt: path)
                }
                try remove(path, directory: true)
            } else {
                try remove(path, directory: false)
                if expected != nil { progress(path) }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw MutyError("Could not remove " + path + ": " + error.localizedDescription) }
    }
    private(set) var hasUnconfirmedSSHRemoval: Bool {
        get { lock.lock(); defer { lock.unlock() }; return unconfirmedSSHRemoval }
        set { lock.lock(); defer { lock.unlock() }; unconfirmedSSHRemoval = newValue }
    }
    private var unconfirmedSSHRemoval = false

    func removeDirectoryViaSSH(_ path: String,
                               elevate: Bool = false, sudoPassword: String? = nil) throws -> Bool {
        guard !localFilesystem, path.hasPrefix("/"), path != "/",
              !path.contains("\0") else { throw MutyError("Invalid remote directory.") }
        try validateDirectoryAncestors(path)
        guard let directory = try attributes(path), directory.isDirectory, !directory.isSymlink,
              try canonical(path).utf8.elementsEqual(path.utf8) else {
            throw MutyError("The remote folder changed. Refresh and try again.")
        }

        // Prove the SSH shell sees the same directory as the SFTP subsystem.
        let token = ".muty-remove-" + UUID().uuidString
        let marker = try BrowserFile.join(path, token)
        do { try createFile(marker) }
        catch is SFTPStatus { return false }
        defer { try? remove(marker, directory: false) }

        let script = """
        cd -P "$1" || exit 81
        test "$(pwd -P)" = "$1" && test -f "$2" && test ! -L "$2" || exit 81
        command -v rm >/dev/null 2>&1 || exit 81
        if [ "$3" = probe ]; then exit 82; fi
        cd / || exit 81
        exec rm -rf -- "$1"
        """
        let password = elevate ? sudoPassword : nil
        if let password, password.utf8.count > 1023 || password.utf8.contains(0) ||
            password.utf8.contains(10) || password.utf8.contains(13) {
            return false
        }
        let prefix: String
        if elevate {
            prefix = password == nil ? "LC_ALL=C sudo -n -- " : "LC_ALL=C sudo -S -p '' -- "
        } else {
            prefix = ""
        }
        guard let driver else { return false }
        func runSSH(mode: String, tty: Bool) throws -> (status: Int32, requiresTTY: Bool) {
            let terminalSetup = tty ? "stty -echo -ixon || exit 81; " : ""
            let command = terminalSetup + prefix + "sh -c " + [script, "muty-remove", path, token, mode].map(SSHNetworking.quote).joined(separator: " ")
            try checkCancellation()
            if mode == "remove" { hasUnconfirmedSSHRemoval = true }
            return try driver.execute(command, tty: tty, password: password,
                                      timeout: mode == "probe" ? 5 : 120, checkCancellation: checkCancellation)
        }

        // Only the probe is allowed to fall back. The destructive request can
        // outlive the local SSH process or fail after removing some entries.
        var tty = false
        do {
            let probe = try runSSH(mode: "probe", tty: false)
            if probe.requiresTTY {
                // PTYs interpret control bytes and may translate them before sudo reads them.
                guard password?.utf8.contains(where: { $0 < 32 || $0 == 127 }) != true else { return false }
                tty = true
                guard try runSSH(mode: "probe", tty: true).status == 82 else { return false }
            } else if probe.status != 82 {
                return false
            }
        } catch {
            try checkCancellation()
            return false
        }
        let status = try runSSH(mode: "remove", tty: tty).status
        guard status == 0, try attributes(path) == nil else {
            throw MutyError("SSH removal did not complete. Refresh and check what remains on the server.")
        }
        hasUnconfirmedSSHRemoval = false
        return true
    }

    // Batch sibling LSTATs without trusting metadata from READDIR.
    private func moveAttributes(_ paths: [String]) throws -> [SFTPAttributes] {
        if localFilesystem {
            return try paths.map { path in
                guard let attrs = try attributes(path) else { throw MutyError("Missing move item: " + path) }
                return attrs
            }
        }
        let requests: [(UInt8, SFTPPacket)] = paths.map { path in
            var packet = SFTPPacket()
            packet.string(path)
            return (7, packet)
        }
        var result = Array(repeating: SFTPAttributes(), count: paths.count)
        try pipeline(requests) { index, kind, reply in
            guard kind == 105 else { throw MutyError("Invalid SFTP attributes response.") }
            result[index] = try reply.attributes()
        }
        return result
    }

    func moveSourceSnapshot(_ path: String, progress: (String) -> Void = { _ in }) throws -> [String: BrowserFile] {
        var entries: [String: BrowserFile] = [:]
        func visit(_ path: String, _ attrs: SFTPAttributes, depth: Int) throws {
            try checkCancellation()
            guard depth < 128 else { throw MutyError("Folder nesting exceeds 128 levels.") }
            guard attrs.isSymlink || attrs.isDirectory || attrs.isRegular else { throw MutyError("The move source changed: " + path) }
            let entry = BrowserFile(name: (path as NSString).lastPathComponent, path: path,
                                    isDirectory: attrs.isDirectory, isSymlink: attrs.isSymlink,
                                    size: attrs.size, modified: attrs.modified,
                                    moveLinkTarget: attrs.isSymlink ? Data(try linkDestination(path).utf8) : nil)
            guard entries.updateValue(entry, forKey: path) == nil else {
                throw MutyError("Cannot safely verify filenames that differ only in Unicode normalization.")
            }
            guard attrs.isDirectory else { progress(path); return }
            let children = try list(path)
            for start in stride(from: 0, to: children.count, by: 32) {
                let paths = children[start..<min(start + 32, children.count)].map(\.path)
                try validateDirectoryAncestors(paths[0])
                for (child, attributes) in zip(paths, try moveAttributes(paths)) {
                    // A previous sibling may have required a long recursive walk.
                    if attributes.isDirectory || attributes.isSymlink {
                        try validateDirectoryAncestors(child)
                        guard try self.attributes(child) == attributes else { throw MutyError("Move item changed: " + child) }
                    }
                    try visit(child, attributes, depth: depth + 1)
                }
            }
        }
        try checkCancellation()
        try validateDirectoryAncestors(path)
        if let attrs = try attributes(path) { try visit(path, attrs, depth: 0) }
        return entries
    }
    func rename(_ old: String, _ new: String, replace: Bool = false) throws {
        if localFilesystem {
            if !replace { return try SMBFileSupport.renameExclusive(old, new) }
            guard Darwin.rename(old, new) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        try checkCancellation()
        if replace {
            guard posixRename else { throw MutyError("This server cannot safely replace a file atomically. Rename or remove the existing file first.") }
            try status(200) { $0.string("posix-rename@openssh.com"); $0.string(old); $0.string(new) }
        } else { try status(18) { $0.string(old); $0.string(new) } }
    }
    private func trackStagedCreation<T>(_ path: String, directory: Bool, link: String? = nil, create: () throws -> T) throws -> T {
        try checkCancellation()
        // The server can create the entry before cancellation interrupts its reply.
        pendingCleanup.append((path, directory, link))
        do { return try create() }
        catch let error as SFTPStatus {
            forgetTemporary(path)
            throw error
        }
    }

    private func removeStagedItem(_ path: String, directory: Bool, link: String?) throws {
        guard let item = try attributes(path) else { return }
        guard item.isSymlink == (link != nil), item.isDirectory == directory else {
            throw MutyError("Temporary SFTP item changed: " + path)
        }
        try validateDirectoryAncestors(path)
        if let link, try !linkDestination(path).utf8.elementsEqual(link.utf8) {
            throw MutyError("Temporary symbolic link changed: " + path)
        }
        try remove(path, directory: directory)
    }

    private func cleanup() throws {
        guard initiated, !pendingCleanup.isEmpty else { return }
        try checkCancellation()
        var remaining: [(String, Bool, String?)] = []
        for (path, directory, link) in pendingCleanup.reversed() {
            do { try removeStagedItem(path, directory: directory, link: link) }
            catch let error as SFTPStatus where error.code == 2 {}
            catch { remaining.append((path, directory, link)) }
        }
        pendingCleanup = remaining.reversed()
    }
    private func forgetTemporary(_ path: String) { pendingCleanup.removeAll { $0.0 == path || $0.0.hasPrefix(path + "/") } }
    func upload(_ local: URL, to remote: String, replace: Bool, preserveOwnership: Bool = false, beforeCommit: (() throws -> Void)? = nil, localFileCopied: ((String, UInt64) -> Void)? = nil, fileStage: ((String, SFTPTransfer.State) -> Void)? = nil, progress: (String, UInt64, UInt64?) -> Void) throws {
        if localFilesystem {
            omittedMetadata = false
            var copied: UInt64 = 0
            var previous: UInt64 = 0
            var current = ""
            try copyLocal(local.path, to: remote, replace: replace, beforeCommit: beforeCommit, fileCopied: { path in
                localFileCopied?(path, copied)
            }) { path, bytes, _ in
                if current != path { current = path; previous = 0 }
                copied += bytes - min(previous, bytes)
                previous = bytes
                progress(path, copied, nil)
            }
            return
        }
        let values = try local.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        let isLink = values.isSymbolicLink == true
        let existing = try attributes(remote)
        if isLink || values.isDirectory == true {
            guard existing == nil else { throw MutyError("A folder already exists: " + remote + ". Folder merging is not supported.") }
        } else {
            guard values.isRegularFile == true else { throw MutyError("Only regular files and folders can be uploaded.") }
            guard existing == nil || (replace && existing!.isRegular && !existing!.isSymlink) else { throw MutyError("Destination exists or is not a regular file: " + remote) }
        }
        let parent = (remote as NSString).deletingLastPathComponent
        let temporary = try BrowserFile.join(parent.isEmpty ? "/" : parent, ".muty-upload-" + UUID().uuidString)
        do {
            if isLink {
                try stageLink(FileManager.default.destinationOfSymbolicLink(atPath: local.path), at: temporary)
                fileStage?(local.path, .copied)
            } else if values.isDirectory == true { try uploadDirectory(local, to: temporary, depth: 0, fileStage: fileStage, progress: progress) }
            else {
                fileStage?(local.path, .copying)
                try uploadFile(local, to: temporary, permissions: existing?.permissions, ownership: preserveOwnership ? existing : nil, progress: progress)
                fileStage?(local.path, .copied)
            }
            try checkCancellation()
            try beforeCommit?()
            do { try rename(temporary, remote, replace: existing != nil) }
            catch let failure as SFTPStatus { throw failure }
            catch where preserveOwnership && posixRename { throw UnverifiedRemoteSave(acknowledged: false) }
            forgetTemporary(temporary)
        } catch { try? cleanup(); throw error }
    }
    private func localCopyStep<T>(_ step: String, path: String, work: () throws -> T) throws -> T {
        do { return try work() }
        catch let error as LocalCopyCleanupError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch {
            let failure = error as NSError
            let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
            throw LocalCopyFailure(path: path, step: step, cause: underlying)
        }
    }

    private func waitForICloudDownload(_ path: String) throws {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        let iCloudRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
            .standardizedFileURL
        guard url.path.hasPrefix(iCloudRoot.path + "/") else { return }
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey]
        var values = try url.resourceValues(forKeys: keys)
        guard values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current else { return }
        try checkCancellation()
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while values.ubiquitousItemDownloadingStatus != .current {
            try checkCancellation()
            if let error = values.ubiquitousItemDownloadingError { throw error }
            guard ContinuousClock.now < deadline else {
                throw MutyError("iCloud download timed out for “\(url.lastPathComponent)”. Download it in Finder and retry.")
            }
            Thread.sleep(forTimeInterval: 0.25)
            url.removeAllCachedResourceValues()
            values = try url.resourceValues(forKeys: keys)
        }
        try checkCancellation()
    }

    private func copyLocal(_ source: String, to target: String, replace: Bool, beforeCommit: (() throws -> Void)?, depth: Int = 0, fileCopied: (String) -> Void, progress: (String, UInt64, UInt64?) -> Void) throws {
        guard depth < 64 else { throw MutyError("Folder nesting exceeds 64 levels.") }
        try checkCancellation()
        guard let a = try attributes(source), a.isRegular || a.isDirectory || a.isSymlink else { throw MutyError("Only regular files, folders and symbolic links can be copied.") }
        if a.isSymlink {
            let from = try SFTPTransferAdapter.localSourcePath(source, client: self)
            let to = try SFTPTransferAdapter.localSourcePath(target, client: self)
            guard from != to else { throw MutyError("An item cannot be copied onto itself.") }
        } else {
            try SFTPTransferAdapter.validateLocalCopy(source, to: target, directory: a.isDirectory)
        }
        let creationDate = a.isSymlink ? nil : try localCopyStep("could not read file attributes", path: source) {
            try FileManager.default.attributesOfItem(atPath: source)[.creationDate] as? Date
        }
        let parent = URL(fileURLWithPath: (target as NSString).deletingLastPathComponent, isDirectory: true)
        let capabilities = try parent.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey])
        let directCopy = !replace && capabilities.volumeSupportsExclusiveRenaming == false
        // Some mounted volumes cannot publish a staged item without replacing
        // an existing destination. Exclusive creation keeps that protection.
        let temporary = directCopy ? target : parent.appendingPathComponent(".muty-copy-" + UUID().uuidString).path
        var ownsTemporary = false
        do {
            if a.isDirectory {
                try mkdir(temporary)
                ownsTemporary = true
                for entry in try localCopyStep("could not list the folder", path: source, work: { try list(source) }) {
                    try copyLocal(entry.path, to: BrowserFile.join(temporary, entry.name), replace: false, beforeCommit: nil, depth: depth + 1, fileCopied: fileCopied, progress: progress)
                }
            } else if a.isSymlink {
                let link = try FileManager.default.destinationOfSymbolicLink(atPath: source)
                guard symlink(link, temporary) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                ownsTemporary = true
            } else {
                try waitForICloudDownload(source)
                let fd = open(source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else {
                    let code = errno
                    throw MutyError("Could not open “\((source as NSString).lastPathComponent)”: \(String(cString: strerror(code)))")
                }
                let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? input.close() }
                var opened = stat()
                guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG else { throw MutyError("Source changed.") }
                let outputFD = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard outputFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                ownsTemporary = true
                let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
                defer { try? output.close() }
                var bytes: UInt64 = 0
                while true {
                    try checkCancellation()
                    let chunk = try localCopyStep("could not read the file", path: source) { try input.readTransferChunk(upToCount: 262144) }
                    guard let data = chunk, !data.isEmpty else { break }
                    try localCopyStep("could not write the file", path: target) { try output.write(contentsOf: data) }
                    bytes += UInt64(data.count)
                    progress(source, bytes, a.size)
                }
                var final = stat()
                guard fstat(fd, &final) == 0, bytes == UInt64(opened.st_size), final.st_size == opened.st_size,
                      final.st_mtimespec.tv_sec == opened.st_mtimespec.tv_sec,
                      final.st_mtimespec.tv_nsec == opened.st_mtimespec.tv_nsec else { throw MutyError("Source changed while copying.") }
                try localCopyStep("file data written, but attributes could not be preserved", path: target) {
                    if try !SMBFileSupport.copyMetadata(from: fd, to: outputFD, parent: parent.path,
                                                        flags: copyfile_flags_t(COPYFILE_METADATA)) {
                        omittedMetadata = true
                    }
                }
                try localCopyStep("could not confirm the data was saved", path: target) { try output.synchronize() }
            }
            if a.isDirectory {
                try localCopyStep("could not preserve folder attributes", path: target) {
                    if SMBFileSupport.isSMB(parent.path) {
                        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW
                        let src = open(source, flags)
                        guard src >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        defer { Darwin.close(src) }
                        let dst = open(temporary, flags)
                        guard dst >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        defer { Darwin.close(dst) }
                        if try !SMBFileSupport.copyMetadata(from: src, to: dst, parent: parent.path,
                                                            flags: copyfile_flags_t(COPYFILE_METADATA)) {
                            omittedMetadata = true
                        }
                    } else if copyfile(source, temporary, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) != 0 {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }
            if let creationDate {
                try localCopyStep("could not preserve the creation date", path: target) {
                    if try !SMBFileSupport.preserveCreationDate(creationDate, at: temporary) { omittedMetadata = true }
                }
            }
            try checkCancellation(); try beforeCommit?()
            if !a.isSymlink { try SFTPTransferAdapter.validateLocalCopy(source, to: target, directory: a.isDirectory) }
            if !directCopy {
                try localCopyStep("could not put the copy in its final location", path: target) {
                    if replace { try rename(temporary, target, replace: true) }
                    else { try SMBFileSupport.publishStagedCopy(temporary, to: target, check: checkCancellation) }
                }
            }
            if a.isRegular { fileCopied(source) }
        } catch {
            if ownsTemporary {
                // A public destination may already contain changes from another client.
                if directCopy {
                    let nested = error as? LocalCopyCleanupError
                    let cause = nested?.leftAtDestination == true ? nested?.cause ?? error : error
                    throw LocalCopyCleanupError(path: target, cause: cause, leftAtDestination: true)
                }
                do { try removeLocalCopyStaging(temporary) }
                catch { throw LocalCopyCleanupError(path: temporary, cause: error) }
            }
            throw error
        }
    }

    private func removeLocalCopyStaging(_ path: String) throws {
        if (try? FileManager.default.removeItem(atPath: path)) != nil { return }
        guard let emptyACL = acl_init(0) else { throw POSIXError(.ENOMEM) }
        defer { acl_free(UnsafeMutableRawPointer(emptyACL)) }
        func unlock(_ item: String) throws {
            guard let info = try attributes(item), !info.isSymlink else { return }
            _ = chflags(item, 0)
            _ = acl_set_file(item, ACL_TYPE_EXTENDED, emptyACL)
            if info.isDirectory {
                guard chmod(item, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                for name in try FileManager.default.contentsOfDirectory(atPath: item) {
                    try unlock(BrowserFile.join(item, name))
                }
            }
        }
        try unlock(path)
        try FileManager.default.removeItem(atPath: path)
    }

    private func uploadDirectory(_ local: URL, to remote: String, depth: Int, fileStage: ((String, SFTPTransfer.State) -> Void)?, progress: (String, UInt64, UInt64?) -> Void) throws {
        guard depth < 64 else { throw MutyError("Folder nesting exceeds 64 levels.") }
        try trackStagedCreation(remote, directory: true) { try mkdir(remote) }
        for local in try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
            try checkCancellation()
            let attrs = try local.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
            let path = try BrowserFile.join(remote, local.lastPathComponent)
            if attrs.isSymbolicLink == true {
                try stageLink(FileManager.default.destinationOfSymbolicLink(atPath: local.path), at: path)
                fileStage?(local.path, .copied)
            } else if attrs.isDirectory == true { try uploadDirectory(local, to: path, depth: depth + 1, fileStage: fileStage, progress: progress) }
            else if attrs.isRegularFile == true {
                fileStage?(local.path, .copying)
                try uploadFile(local, to: path, permissions: nil, progress: progress)
                fileStage?(local.path, .copied)
            }
            else { throw MutyError("Unsupported local file: " + local.lastPathComponent) }
        }
    }
    private func uploadFile(_ local: URL, to remote: String, permissions: UInt32?, ownership: SFTPAttributes? = nil, progress: (String, UInt64, UInt64?) -> Void) throws {
        let fd = open(local.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw MutyError("Source is not a regular file.") }
        let handle = try trackStagedCreation(remote, directory: false) { try openNewFile(remote) }
        var handleClosed = false
        defer { if !handleClosed { try? close(handle) } }
        var offset: UInt64 = 0
        progress(local.lastPathComponent, 0, UInt64(info.st_size))
        var acknowledged: UInt64 = 0
        while true {
            var requests: [(UInt8, SFTPPacket)] = []
            var lengths: [UInt64] = []
            for _ in 0..<32 {
                try checkCancellation()
                guard let data = try file.readTransferChunk(upToCount: 32768), !data.isEmpty else { break }
                var packet = SFTPPacket()
                packet.string(handle); packet.u64(offset); packet.string(data)
                requests.append((6, packet)); lengths.append(UInt64(data.count))
                offset += UInt64(data.count)
            }
            if requests.isEmpty { break }
            try pipeline(requests) { index, kind, _ in
                guard kind == 101 else { throw MutyError("Invalid SFTP write response.") }
                acknowledged += lengths[index]
                progress(local.lastPathComponent, acknowledged, UInt64(info.st_size))
            }
        }
        var final = stat(), pathInfo = stat()
        guard offset == UInt64(info.st_size), fstat(fd, &final) == 0,
              final.st_size == info.st_size,
              final.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              final.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              final.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
              lstat(local.path, &pathInfo) == 0, pathInfo.st_dev == info.st_dev, pathInfo.st_ino == info.st_ino
        else { throw MutyError("Source file changed while uploading. Try again.") }
        if let ownership {
            guard let owner = ownership.owner, let group = ownership.group, let mode = ownership.permissions else {
                throw MutyError("The server did not provide ownership information. The original file was not replaced.")
            }
            // Chown first: it can clear setuid/setgid bits. Refuse replacement if
            // the server cannot preserve the original Unix owner and group.
            try status(10) { $0.string(handle); $0.u32(2); $0.u32(owner); $0.u32(group) }
            try status(10) { $0.string(handle); $0.u32(4); $0.u32(mode & 0o7777) }
        } else {
            try status(10) { $0.string(handle); $0.u32(4); $0.u32((permissions ?? UInt32(info.st_mode)) & 0o777) }
        }
        try close(handle); handleClosed = true
    }
    // Return false only when the server did not advertise copy-data.
    // The caller retains its download/upload fallback for those servers.
    func copyRemote(_ source: String, to destination: String,
                    progress: (String, UInt64, UInt64?) -> Void) throws -> Bool {
        guard copyData else { return false }
        try validateDirectoryAncestors(source)
        try validateDirectoryAncestors(destination)
        guard try attributes(destination) == nil else { throw MutyError("Destination already exists.") }
        let parent = (destination as NSString).deletingLastPathComponent
        let temporary = try BrowserFile.join(parent, ".muty-copy-" + UUID().uuidString)
        do {
            try copyRemoteItem(source, to: temporary, depth: 0, progress: progress)
            try checkCancellation()
            try validateDirectoryAncestors(destination)
            try rename(temporary, destination)
            forgetTemporary(temporary)
            return true
        } catch let error as SFTPStatus where error.code == 8 {
            try? cleanup()
            copyData = false
            return false
        } catch {
            try? cleanup()
            throw error
        }
    }
    private func copyRemoteItem(_ source: String, to destination: String, depth: Int,
                                progress: (String, UInt64, UInt64?) -> Void) throws {
        try checkCancellation()
        guard depth < 64 else { throw MutyError("Folder nesting exceeds 64 levels.") }
        try validateDirectoryAncestors(source)
        try validateDirectoryAncestors(destination)
        guard let attrs = try attributes(source) else { throw MutyError("File is missing: " + source) }
        if attrs.isSymlink {
            try stageLink(linkDestination(source), at: destination)
        } else if attrs.isDirectory {
            guard try canonical(source) == source else { throw MutyError("Remote directory changed.") }
            let entries = try list(source)
            try trackStagedCreation(destination, directory: true) { try mkdir(destination) }
            for entry in entries {
                try copyRemoteItem(entry.path, to: BrowserFile.join(destination, entry.name),
                                   depth: depth + 1, progress: progress)
            }
        } else {
            let (readHandle, opened) = try openReadFile(source)
            defer { if initiated { try? close(readHandle) } }
            guard let size = opened.size else {
                throw SFTPStatus(code: 8, message: "Server-side copying requires a file size.")
            }
            let writeHandle = try trackStagedCreation(destination, directory: false) { try openNewFile(destination) }
            var writeClosed = false
            defer { if !writeClosed && initiated { try? close(writeHandle) } }
            var offset: UInt64 = 0
            let name = (source as NSString).lastPathComponent
            progress(name, 0, opened.size)
            repeat {
                try checkCancellation()
                let length = min(UInt64(8 * 1024 * 1024), size - offset)
                // A zero-length request copies through EOF, including empty files.
                try status(200) {
                    $0.string("copy-data"); $0.string(readHandle); $0.u64(offset); $0.u64(length)
                    $0.string(writeHandle); $0.u64(offset)
                }
                offset += length
                progress(name, offset, opened.size)
            } while offset < size
            let copied = try handleAttributes(writeHandle)
            guard opened.size == nil || copied.size == opened.size else { throw MutyError("Remote file changed while copying.") }
            let finalSource = try handleAttributes(readHandle)
            guard finalSource.isRegular, finalSource.size == opened.size, finalSource.modified == opened.modified else {
                throw MutyError("Remote file changed while copying.")
            }
            try status(10) {
                $0.string(writeHandle); $0.u32(4); $0.u32((opened.permissions ?? 0o600) & 0o777)
            }
            try close(writeHandle)
            writeClosed = true
        }
    }
    func download(_ remote: String, to local: URL, replace: Bool, beforeCommit: (() throws -> Void)? = nil, fileStage: ((String, SFTPTransfer.State) -> Void)? = nil, progress: (String, UInt64, UInt64?) -> Void) throws {
        guard let attrs = try attributes(remote) else { throw MutyError("File is missing: " + remote) }
        let existing = try Self.localAttributes(local.path)
        let exists = existing != nil
        guard !exists || (replace && existing?.isRegular == true && attrs.isRegular) else { throw MutyError("Destination exists. Folder merging is not supported.") }
        let temporary = local.deletingLastPathComponent().appendingPathComponent(".muty-download-" + UUID().uuidString)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: temporary) } }
        if attrs.isSymlink {
            try downloadLink(remote, to: temporary.path)
            fileStage?(remote, .copied)
        } else if attrs.isDirectory {
            let canonicalSource = try canonical(remote)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try downloadDirectory(canonicalSource, to: temporary, root: canonicalSource, depth: 0, fileStage: fileStage, progress: progress)
        } else {
            guard attrs.isRegular else { throw MutyError("Only regular files and folders can be downloaded.") }
            fileStage?(remote, .copying)
            try downloadFile(canonical(remote), to: temporary, size: attrs.size, progress: progress)
            fileStage?(remote, .copied)
        }
        try checkCancellation()
        if replace { try beforeCommit?() }
        if replace && exists {
            guard Darwin.rename(temporary.path, local.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            try SMBFileSupport.publishStagedCopy(temporary.path, to: local.path, check: checkCancellation)
        }
        published = true
    }
    private func downloadDirectory(_ remote: String, to local: URL, root: String, depth: Int, fileStage: ((String, SFTPTransfer.State) -> Void)?, progress: (String, UInt64, UInt64?) -> Void) throws {
        guard depth < 64 else { throw MutyError("Folder nesting exceeds 64 levels.") }
        let canonicalPath = try canonical(remote)
        guard canonicalPath == root || canonicalPath.hasPrefix(root == "/" ? "/" : root + "/"),
              let directoryAttrs = try attributes(remote), directoryAttrs.isDirectory, !directoryAttrs.isSymlink else {
            throw MutyError("Remote directory changed or escaped the selected folder. Try again.")
        }
        let entries = try list(canonicalPath)
        guard try canonical(remote) == canonicalPath else { throw MutyError("Remote directory changed while reading. Try again.") }
        for entry in entries {
            try checkCancellation()
            let destination = local.appendingPathComponent(entry.name, isDirectory: entry.isDirectory)
            if entry.isSymlink {
                try downloadLink(entry.path, to: destination.path)
                fileStage?(entry.path, .copied)
            } else if entry.isDirectory {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try downloadDirectory(entry.path, to: destination, root: root, depth: depth + 1, fileStage: fileStage, progress: progress)
            } else {
                guard let attrs = try attributes(entry.path), attrs.isRegular, !attrs.isSymlink else { throw MutyError("Unsupported remote file: " + entry.name) }
                let resolved = try canonical(entry.path)
                guard resolved.hasPrefix(root == "/" ? "/" : root + "/") else { throw MutyError("Remote file escaped the selected folder.") }
                fileStage?(entry.path, .copying)
                try downloadFile(resolved, to: destination, size: attrs.size, progress: progress)
                fileStage?(entry.path, .copied)
            }
        }
    }
    func validateDirectoryAncestors(_ path: String) throws {
        if localFilesystem {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                guard let a = try attributes(parent), a.isDirectory, !a.isSymlink else { throw MutyError("Directory changed or became a symbolic link.") }
                if parent == "/" { break }; parent = (parent as NSString).deletingLastPathComponent
            }
            return
        }
        try validateRemoteDirectories(startingAt: (path as NSString).deletingLastPathComponent)
    }

    private func validateRemoteDirectories(startingAt directory: String) throws {
        var parent = directory
        var ancestors: [String] = []
        while !parent.isEmpty {
            ancestors.append(parent)
            if parent == "/" { break }
            parent = (parent as NSString).deletingLastPathComponent
        }
        for start in stride(from: 0, to: ancestors.count, by: 16) {
            let batch = Array(ancestors[start..<min(start + 16, ancestors.count)])
            let requests: [(UInt8, SFTPPacket)] = batch.flatMap { path -> [(UInt8, SFTPPacket)] in
                var packet = SFTPPacket(); packet.string(path)
                return [(7, packet), (16, packet)]
            }
            try pipeline(requests) { index, kind, reply in
                let path = batch[index / 2]
                let valid: Bool
                if index.isMultiple(of: 2) {
                    guard kind == 105 else { throw MutyError("Invalid SFTP attributes response.") }
                    let attrs = try reply.attributes()
                    valid = attrs.isDirectory && !attrs.isSymlink
                } else {
                    guard kind == 104, try reply.u32() == 1 else { throw MutyError("Invalid SFTP path response.") }
                    valid = try reply.text() == path
                }
                guard valid else { throw MutyError("A directory changed or became a symbolic link: " + path) }
            }
        }
    }
    func setPermissions(_ path: String, _ mode: UInt32) throws {
        guard !localFilesystem else { throw MutyError("Local permission changes require a verified file identity.") }
        try validateDirectoryAncestors(path)
        guard let a = try attributes(path), !a.isSymlink else { throw MutyError("File is missing or is a symbolic link.") }
        try status(9) { $0.string(path); $0.u32(4); $0.u32(mode) }
    }
    func readDocument(_ path: String) throws -> RemoteTextSnapshot {
        guard let before = try attributes(path) else {
            throw MutyError("The file no longer exists.")
        }
        guard before.isRegular, !before.isSymlink else {
            throw TextDocumentReadError.nonRegularFile
        }
        guard let size = before.size, size <= RemoteTextSnapshot.maximumBytes else {
            throw MutyError(RemoteTextSnapshot.limitMessage)
        }
        let directory = try Self.documentTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("contents")
        try downloadFile(path, to: file, size: size, maximumBytes: RemoteTextSnapshot.maximumBytes, progress: { _, _, _ in })
        guard let after = try attributes(path), before == after else {
            throw MutyError("The file changed while reading. Open it again.")
        }
        let bytes = try Data(contentsOf: file)
        return try RemoteTextSnapshot(bytes: bytes, attributes: after)
    }
    func saveDocument(_ path: String, bytes: Data, expected: RemoteTextSnapshot) throws -> RemoteTextSnapshot {
        _ = try RemoteTextSnapshot(bytes: bytes, attributes: expected.attributes)
        let directory = try Self.documentTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("contents")
        try bytes.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try upload(file, to: path, replace: true, preserveOwnership: true, beforeCommit: {
            let latest = try self.readDocument(path)
            guard latest == expected else {
                throw RemoteTextConflict(latest: latest)
            }
        }, progress: { _, _, _ in })
        let result: RemoteTextSnapshot
        do { result = try readDocument(path) }
        catch { throw UnverifiedRemoteSave(acknowledged: true) }
        guard result.bytes == bytes else {
            throw RemoteTextConflict(latest: result)
        }
        return result
    }
    private static func documentTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty-editor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
    private func openReadFile(_ remote: String) throws -> (Data, SFTPAttributes) {
        guard let before = try attributes(remote), before.isRegular, !before.isSymlink else {
            throw MutyError("Remote file changed or is not regular.")
        }
        let remoteHandle = try handle(3) { $0.string(remote); $0.u32(1); $0.u32(0) }
        do {
            let opened = try handleAttributes(remoteHandle)
            guard opened.isRegular, before.size == opened.size, before.modified == opened.modified,
                  let after = try attributes(remote), after.isRegular, !after.isSymlink,
                  after.size == opened.size, after.modified == opened.modified else {
                throw MutyError("Remote file changed while opening. Try again.")
            }
            return (remoteHandle, opened)
        } catch {
            try? close(remoteHandle)
            throw error
        }
    }
    func readTextPreview(_ path: String) throws -> TextPreviewContent {
        let (handle, attributes) = try openReadFile(path)
        defer { if initiated { try? close(handle) } }
        guard let size = attributes.size else { throw MutyError("Remote file size unavailable.") }
        let count = min(size, UInt64(TextPreviewContent.limit))
        var bytes = Data(count: Int(count))
        try downloadBlocks(handle, size: count, write: { offset, data in
            let start = Int(offset)
            bytes.replaceSubrange(start..<(start + data.count), with: data)
        }, progress: { _ in })
        return try TextPreviewContent(bytes: bytes, attributes: attributes)
    }

    private func downloadBlocks(_ handle: Data, size: UInt64, write: (UInt64, Data) throws -> Void,
                                progress: (UInt64) -> Void) throws {
        var nextOffset: UInt64 = 0
        var received: UInt64 = 0
        var shortReads: [(UInt64, UInt32)] = []
        while nextOffset < size || !shortReads.isEmpty {
            var ranges = Array(shortReads.prefix(32))
            shortReads.removeFirst(ranges.count)
            while ranges.count < 32 && nextOffset < size {
                let length = UInt32(min(32768, size - nextOffset))
                ranges.append((nextOffset, length))
                nextOffset += UInt64(length)
            }
            let requests: [(UInt8, SFTPPacket)] = ranges.map { offset, length in
                var packet = SFTPPacket()
                packet.string(handle); packet.u64(offset); packet.u32(length)
                return (5, packet)
            }
            try pipeline(requests) { index, kind, reply in
                guard kind == 103 else { throw MutyError("Invalid SFTP data response.") }
                let (offset, length) = ranges[index]
                let data = try reply.string()
                guard !data.isEmpty, data.count <= Int(length) else { throw MutyError("Invalid SFTP file data.") }
                try write(offset, data)
                received += UInt64(data.count)
                if data.count < Int(length) {
                    shortReads.append((offset + UInt64(data.count), length - UInt32(data.count)))
                }
                progress(received)
            }
        }
        guard received == size else { throw MutyError("Remote file changed while downloading. Try again.") }
    }
    private func downloadFile(_ remote: String, to local: URL, size: UInt64?, maximumBytes: UInt64? = nil, progress: (String, UInt64, UInt64?) -> Void) throws {
        let fd = open(local.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let (remoteHandle, opened) = try openReadFile(remote)
        defer { if initiated { try? close(remoteHandle) } }
        let expectedSize = opened.size ?? size
        if let maximumBytes, let expectedSize, expectedSize > maximumBytes {
            throw MutyError(RemoteTextSnapshot.limitMessage)
        }
        var offset: UInt64 = 0
        progress((remote as NSString).lastPathComponent, 0, size)
        if let expectedSize {
            try downloadBlocks(remoteHandle, size: expectedSize, write: { offset, data in
                try file.seek(toOffset: offset)
                try file.write(contentsOf: data)
            }) { bytes in
                offset = bytes
                progress((remote as NSString).lastPathComponent, bytes, expectedSize)
            }
        } else {
            while true {
                try checkCancellation()
                do {
                    var (kind, response) = try request(5) { $0.string(remoteHandle); $0.u64(offset); $0.u32(32768) }
                    guard kind == 103 else { throw MutyError("Invalid SFTP data response.") }
                    let data = try response.string()
                    guard !data.isEmpty, data.count <= 32768, offset <= UInt64.max - UInt64(data.count) else { throw MutyError("Invalid SFTP file data.") }
                    if let maximumBytes, offset + UInt64(data.count) > maximumBytes { throw MutyError(RemoteTextSnapshot.limitMessage) }
                    try file.write(contentsOf: data); offset += UInt64(data.count)
                    progress((remote as NSString).lastPathComponent, offset, size)
                } catch let error as SFTPStatus where error.code == 1 { break }
            }
        }
        guard size == nil || offset == size else { throw MutyError("Remote file changed while downloading. Try again.") }
        let final = try handleAttributes(remoteHandle)
        guard final.isRegular, final.size == opened.size, final.modified == opened.modified else {
            throw MutyError("Remote file changed while downloading. Try again.")
        }
        try file.synchronize(); try file.close()
    }
}
private extension String { var withLeadingSlash: String { "/" + self } }
