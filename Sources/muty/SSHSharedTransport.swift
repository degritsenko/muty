import Foundation
import Darwin
import SwiftTerm

@MainActor
final class SSHSharedTransport: LocalProcessDelegate {
    let directory: URL
    let socketPath: String
    let profile: SessionProfile
    let jumpProfile: SessionProfile?
    var tunnelManager: ActiveTunnelManager?
    private var closed = false
    private let closeCompletion = DispatchGroup()
    private var owners = Set<UUID>()
    private var retainedConnection: SSHConnection?
    private var masterProcess: LocalProcess!
    private var masterEnded = false
    private var onData: ((ArraySlice<UInt8>) -> Void)?
    private var onExit: (() -> Void)?

    func retain(_ connection: SSHConnection) { owners.insert(connection.id) }

    func release(_ connection: SSHConnection, completion: @escaping @Sendable () -> Void) {
        owners.remove(connection.id)
        if !owners.isEmpty {
            if connection.ownsMasterProcess { retainedConnection = connection }
            completion()
            return
        }
        close(completion: completion)
        retainedConnection?.finishRetainedTransport()
        retainedConnection = nil
    }

    var hasOtherOwners: Bool { owners.count > 1 }

    func start(arguments: [String], environment: [String],
               onData: @escaping (ArraySlice<UInt8>) -> Void, onExit: @escaping () -> Void) throws {
        self.onData = onData
        self.onExit = onExit
        masterProcess = LocalProcess(delegate: self)
        masterProcess.startProcess(executable: "/usr/bin/ssh", args: arguments, environment: environment)
        guard masterProcess.shellPid > 0 else { throw MutyError("Could not start the SSH transport.") }
    }

    func send(_ data: ArraySlice<UInt8>) { masterProcess?.send(data: data) }

    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        let bytes = Array(slice)
        DispatchQueue.main.async { [weak self] in self?.onData?(bytes[...]) }
    }

    nonisolated func getWindowSize() -> winsize {
        winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
    }

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            masterEnded = true
            onExit?()
        }
    }

    init(profile: SessionProfile, jumpProfile: SessionProfile? = nil) throws {
        self.profile = profile
        self.jumpProfile = jumpProfile
        directory = URL(fileURLWithPath: "/tmp/muty-mux-" + UUID().uuidString, isDirectory: true)
        socketPath = directory.appendingPathComponent("c").path
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    var isReady: Bool { !closed && !masterEnded && FileManager.default.fileExists(atPath: socketPath) }
    var masterArguments: [String] {
        ["-M", "-S", socketPath, "-v", "-E", directory.appendingPathComponent("transport.log").path,
         "-o", "ControlPersist=no"]
    }
    var negotiatedCipher: String? {
        guard isReady,
              let handle = try? FileHandle(forReadingFrom: directory.appendingPathComponent("transport.log")) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 131072) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        func cipher(_ direction: String) -> String? {
            guard let line = lines.last(where: { $0.hasPrefix("debug1: kex: " + direction + " cipher: ") }),
                  let range = line.range(of: " cipher: ") else { return nil }
            let value = String(line[range.upperBound...].prefix(while: { !$0.isWhitespace }))
            guard !value.isEmpty, value.count < 100,
                  value.utf8.allSatisfy({ (45...57).contains($0) || (64...90).contains($0) || (97...122).contains($0) }) else { return nil }
            return value
        }
        guard let incoming = cipher("server->client"), let outgoing = cipher("client->server") else { return nil }
        return incoming == outgoing ? incoming : "↓ \(incoming) · ↑ \(outgoing)"
    }
    var diagnosticOutput: String {
        guard let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent("transport.log")) else { return "" }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 128 * 1024) else { return "" }
        return String(decoding: data, as: UTF8.self)
            .components(separatedBy: "\n").filter { !$0.hasPrefix("debug") && !$0.hasPrefix("Authenticated to ") }.joined(separator: "\r\n")
    }
    func close(completion: (@Sendable () -> Void)? = nil) {
        if closed {
            if let completion { closeCompletion.notify(queue: .global(qos: .utility), execute: completion) }
            return
        }
        closeCompletion.enter()
        if let completion { closeCompletion.notify(queue: .global(qos: .utility), execute: completion) }
        closed = true
        onData = nil
        onExit = nil
        let masterProcess = self.masterProcess
        let masterPID = masterProcess?.shellPid ?? 0
        tunnelManager?.connectionEnded(); tunnelManager = nil
        let directory = self.directory
        let closeCompletion = self.closeCompletion
        let args = ["-F", "/dev/null", "-S", socketPath, "-p", String(profile.port), "-l", profile.user, "-O", "exit", "--", profile.host]
        SSHConnection.cleanup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                masterProcess?.terminate()
                if masterPID > 0 {
                    // terminate() cancels SwiftTerm's exit monitor, so reap the child here.
                    let deadline = Date().addingTimeInterval(2)
                    var result: pid_t
                    repeat {
                        result = waitpid(masterPID, nil, WNOHANG)
                        if result == 0 { usleep(10_000) }
                    } while result == -1 && errno == EINTR || result == 0 && Date() < deadline
                    if result == 0 {
                        _ = kill(masterPID, SIGKILL)
                        while waitpid(masterPID, nil, 0) == -1 && errno == EINTR {}
                    }
                }
                try? FileManager.default.removeItem(at: directory)
                SSHConnection.cleanup.leave()
                closeCompletion.leave()
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh"); process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let deadline = Date().addingTimeInterval(2)
                while process.isRunning && Date() < deadline { usleep(10_000) }
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            } catch {}
        }
    }
    func clientArguments() -> [String] {
        // A missing/dead master must fail instead of silently making a new connection.
        ["-F", "/dev/null", "-o", "ControlPath=" + socketPath, "-o", "ControlMaster=no",
         "-o", "ControlPersist=no", "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes",
         "-o", "IdentityAgent=none", "-o", "IdentityFile=none", "-o", "PubkeyAuthentication=no",
         "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=no"]
    }
}
