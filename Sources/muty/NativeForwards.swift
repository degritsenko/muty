import Foundation
import Darwin
import CLibSSH

// All channel state is confined to the driver's thread. Workers return only
// connected descriptors, never libssh pointers.
final class NativeForwards {
    struct Change {
        let rule: PortForward
        let start: Bool
        let listener: FileHandle?
        let result: CheckedContinuation<Void, Error>
        let deadline = SuspendingClock.now.advanced(by: .seconds(20))
    }

    private var listeners: [UUID: (PortForward, FileHandle)] = [:]
    private var remote: [Int: PortForward] = [:]
    private var peers: [Peer] = []
    private var incoming: [Peer] = []
    private let callbacks = UnsafeMutablePointer<ssh_callbacks_struct>.allocate(capacity: 1)
    private var x11: NativeX11?
    private var signal: @Sendable () -> Void = {}
    private var probeStarted: SuspendingClock.Instant?
    private var changes: [Change] = []
    private var current: Change?
    private let limit = 64

    init() { callbacks.initialize(to: ssh_callbacks_struct()) }
    deinit { callbacks.deinitialize(count: 1); callbacks.deallocate() }

    func install(_ session: ssh_session, signal: @escaping @Sendable () -> Void) throws {
        self.signal = signal
        callbacks.pointee.size = MemoryLayout<ssh_callbacks_struct>.size
        callbacks.pointee.userdata = Unmanaged.passUnretained(self).toOpaque()
        callbacks.pointee.channel_open_request_forwarded_tcpip_function = { session, _, port, _, _, context in
            guard let context, let session else { return nil }
            let owner = Unmanaged<NativeForwards>.fromOpaque(context).takeUnretainedValue()
            guard let rule = owner.remote[Int(port)] else { return nil }
            return owner.accept(session, .connect(rule.destinationHost, rule.destinationPort))
        }
        callbacks.pointee.channel_open_request_x11_function = { session, _, _, context in
            guard let context, let session else { return nil }
            let owner = Unmanaged<NativeForwards>.fromOpaque(context).takeUnretainedValue()
            guard let x11 = owner.x11 else { return nil }
            return owner.accept(session, .authorize(x11))
        }
        guard ssh_set_callbacks(session, callbacks) == SSH_OK else { throw MutyError("Cannot configure forwarding.") }
    }

    func enableX11(_ configuration: NativeX11) { x11 = configuration }

    private func accept(_ session: ssh_session, _ state: Peer.State) -> ssh_channel? {
        guard peers.count + incoming.count < limit, let channel = ssh_channel_new(session) else { return nil }
        incoming.append(Peer(channel, nil, state))
        return channel
    }

    func bridge(_ channel: ssh_channel, _ handle: FileHandle) {
        peers.append(Peer(channel, handle, .stream))
    }

    func close() {
        for peer in peers + incoming { ssh_channel_free(peer.channel) }
        peers.removeAll()
        incoming.removeAll()
        x11 = nil
        listeners.removeAll()
        remote.removeAll()
        current?.result.resume(throwing: CancellationError())
        current = nil
        for change in changes { change.result.resume(throwing: CancellationError()) }
        changes.removeAll()
    }

    var descriptors: [pollfd] {
        listeners.values.map { pollfd(fd: $0.1.fileDescriptor, events: Int16(POLLIN), revents: 0) }
            + peers.compactMap { $0.descriptor }
    }

    // Only one SSH global request can be outstanding, including keepalives.
    func control(_ session: ssh_session, _ submitted: [Change], probe: Bool,
                 onReply: (SuspendingClock.Instant, Duration) -> Void) throws -> Bool {
        // Local and SOCKS listeners never use the SSH global request slot.
        for change in submitted {
            if change.rule.kind == .remote {
                changes.append(change)
                continue
            }
            if let handle = change.listener {
                listeners[change.rule.id] = (change.rule, handle)
            } else {
                listeners.removeValue(forKey: change.rule.id)
            }
            change.result.resume()
        }
        if probeStarted != nil || (probe && current == nil && changes.isEmpty) {
            let start = probeStarted ?? .now
            let rc = muty_probe(session)
            if rc == SSH_AGAIN {
                probeStarted = start
                // Never reuse a pending request: a late reply could be mistaken
                // for confirmation of a remote listener.
                if start.duration(to: .now) >= .seconds(5), !changes.isEmpty {
                    for change in changes {
                        change.result.resume(throwing: MutyError("Remote forwarding unavailable: the server has not answered the SSH keepalive."))
                    }
                    changes.removeAll()
                }
            } else {
                probeStarted = nil
                // OpenSSH normally replies SSH_MSG_REQUEST_FAILURE to keepalive.
                if rc == SSH_OK || ssh_get_error_code(UnsafeMutableRawPointer(session)) == SSH_REQUEST_DENIED.rawValue {
                    onReply(start, start.duration(to: .now))
                }
            }
            return true
        }
        if current == nil && !changes.isEmpty { current = changes.removeFirst() }
        guard let change = current else { return false }
        let rule = change.rule
        guard SuspendingClock.now < change.deadline else { throw MutyError("SSH tunnel control timed out.") }
        // The server reports the accepted address, which can differ from
        // the requested bind address. Never guess between same-port rules.
        if change.start && remote[rule.listenPort] != nil {
            change.result.resume(throwing: MutyError("Use a distinct port for each remote listener."))
            current = nil
            return false
        }
        let rc = change.start
            ? ssh_channel_listen_forward(session, rule.bindAddress, Int32(rule.listenPort), nil)
            : ssh_channel_cancel_forward(session, rule.bindAddress, Int32(rule.listenPort))
        if rc == SSH_AGAIN { return false }
        if rc != SSH_OK {
            change.result.resume(throwing: MutyError("SSH server rejected the tunnel request."))
            current = nil
            return false
        }
        remote[rule.listenPort] = change.start ? rule : nil
        current = nil
        change.result.resume()
        return false
    }

    func pump(_ session: ssh_session, read: (ssh_channel, Int32) throws -> [UInt8],
              write: (Data, ssh_channel) throws -> Int) -> Bool {
        peers += incoming
        incoming.removeAll(keepingCapacity: true)
        for (rule, listener) in listeners.values {
            let fd = muty_nonblocking(Darwin.accept(listener.fileDescriptor, nil, nil))
            guard fd >= 0 else { continue }
            let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard peers.count < limit, let channel = ssh_channel_new(session) else { continue }
            peers.append(Peer(channel, socket, rule.kind == .socks ? .greeting : .open(rule.destinationHost, rule.destinationPort, false)))
        }
        var progress = false
        var finished = Set<ObjectIdentifier>()
        for peer in peers {
            do {
                if try peer.step(signal, read, write) { progress = true }
            } catch {
                finished.insert(ObjectIdentifier(peer))
                ssh_channel_free(peer.channel)
            }
        }
        if !finished.isEmpty { peers.removeAll { finished.contains(ObjectIdentifier($0)) } }
        return progress || !incoming.isEmpty
    }

    private final class Dial: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<FileHandle, Error>?
        var result: Result<FileHandle, Error>? { lock.withLock { value } }

        init(_ host: String, _ port: Int, _ signal: @escaping @Sendable () -> Void) {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard self != nil else { return }
                let fd = muty_endpoint(host, Int32(port), 0)
                let result: Result<FileHandle, Error> = fd < 0 ? .failure(POSIXError(.ECONNREFUSED))
                    : .success(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
                self?.lock.withLock { self?.value = result }
                signal()
            }
        }
    }

    private final class Peer {
        enum State {
            case greeting, request, open(String, Int, Bool), reject
            case authorize(NativeX11), connect(String, Int), dialing(Dial), stream
        }
        let channel: ssh_channel
        var socket: FileHandle?
        var state: State
        var toSSH = Data(), toSocket = Data()
        var localEOF = false, remoteEOF = false
        let deadline = SuspendingClock.now.advanced(by: .seconds(20))

        init(_ channel: ssh_channel, _ socket: FileHandle?, _ state: State) {
            self.channel = channel
            self.socket = socket
            self.state = state
        }

        var descriptor: pollfd? {
            guard let socket else { return nil }
            var events: Int32 = toSocket.isEmpty ? 0 : POLLOUT
            switch state {
            case .greeting, .request: events |= POLLIN
            case .stream where !localEOF && toSSH.isEmpty: events |= POLLIN
            default: break
            }
            return events == 0 ? nil : pollfd(fd: socket.fileDescriptor, events: Int16(events), revents: 0)
        }

        func step(_ signal: @escaping @Sendable () -> Void, _ read: (ssh_channel, Int32) throws -> [UInt8],
                  _ write: (Data, ssh_channel) throws -> Int) throws -> Bool {
            let end = POSIXError(.ECONNRESET)
            if case .stream = state {} else if SuspendingClock.now >= deadline { throw end }
            var progress = false
            if let socket, !toSocket.isEmpty {
                let sent = toSocket.withUnsafeBytes { Darwin.write(socket.fileDescriptor, $0.baseAddress, $0.count) }
                if sent > 0 { toSocket.removeFirst(sent); progress = true }
                else if sent < 0 && errno != EAGAIN && errno != EINTR { throw end }
            }
            switch state {
            case .reject:
                if toSocket.isEmpty { throw end }
                return progress
            case .authorize(let x):
                let bytes = try read(channel, 0)
                if bytes.isEmpty {
                    if ssh_channel_is_eof(channel) != 0 { throw end }
                    return false
                }
                toSocket.append(contentsOf: bytes)
                if try x.authorize(&toSocket) { state = .connect(x.host, x.port) }
                return true
            case .connect(let host, let port):
                state = .dialing(Dial(host, port, signal))
                return false
            case .dialing(let dial):
                guard let result = dial.result else { return false }
                socket = try result.get()
                state = .stream
                return true
            case .open(let host, let port, let socks):
                let rc = ssh_channel_open_forward(channel, host, Int32(port), "127.0.0.1", 0)
                if rc == SSH_AGAIN { return progress }
                if socks { reply(rc == SSH_OK ? 0 : 5) }
                else if rc != SSH_OK { throw end }
                if rc == SSH_OK { state = .stream }
                return true
            case .greeting, .request:
                if try parseSOCKS() { return true }
                guard try receive() else { return progress }
                return true
            case .stream:
                if toSocket.isEmpty && !remoteEOF {
                    toSocket = Data(try read(channel, 0))
                    if !toSocket.isEmpty { progress = true }
                    else if ssh_channel_is_eof(channel) != 0 || ssh_channel_is_closed(channel) != 0 {
                        remoteEOF = true
                        if let socket { shutdown(socket.fileDescriptor, SHUT_WR) }
                        progress = true
                    }
                }
                if remoteEOF && (localEOF || ssh_channel_is_closed(channel) != 0) { throw end }
                if !localEOF && toSSH.isEmpty {
                    if try receive() { progress = true }
                }
                if !toSSH.isEmpty {
                    let n = try write(toSSH, channel)
                    if n > 0 { toSSH.removeFirst(n); progress = true }
                }
                return progress
            }
        }

        func receive() throws -> Bool {
            guard let socket else { throw POSIXError(.EBADF) }
            var bytes = [UInt8](repeating: 0, count: 32768)
            let n = Darwin.read(socket.fileDescriptor, &bytes, bytes.count)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { return false }
            if n == 0, case .stream = state {
                let rc = ssh_channel_send_eof(channel)
                if rc == SSH_AGAIN { return false }
                guard rc == SSH_OK else { throw POSIXError(.EPIPE) }
                localEOF = true
            } else if n > 0 { toSSH.append(contentsOf: bytes.prefix(n)) }
            else { throw POSIXError(.ECONNRESET) }
            return true
        }

        func reply(_ code: UInt8) {
            toSocket.append(contentsOf: [5,code,0,1,0,0,0,0,0,0])
            if code != 0 { state = .reject }
        }

        // Consume just the handshake, preserving pipelined application bytes.
        func parseSOCKS() throws -> Bool {
            let b = Array(toSSH.prefix(262))
            guard b.count >= 2 else { return false }
            guard b[0] == 5 else { throw POSIXError(.EPROTO) }
            if case .greeting = state {
                let length = 2 + Int(b[1])
                guard b.count >= length else { return false }
                let allowed = b[2..<length].contains(0)
                toSocket.append(contentsOf: [5, allowed ? 0 : 255])
                toSSH.removeFirst(length)
                state = allowed ? .request : .reject
                return true
            }
            guard b.count >= 5 else { return false }
            guard b[1] == 1, b[2] == 0 else { reply(7); return true }
            let host: String
            let end: Int
            switch b[3] {
            case 1, 4:
                end = b[3] == 1 ? 8 : 20
                guard b.count >= end + 2 else { return false }
                var address = [CChar](repeating: 0, count: 46)
                guard b.withUnsafeBytes({ inet_ntop(b[3] == 1 ? AF_INET : AF_INET6,
                    $0.baseAddress!.advanced(by: 4), &address, 46) }) != nil else { throw POSIXError(.EINVAL) }
                host = String(cString: address)
            case 3:
                end = 5 + Int(b[4])
                guard b.count >= end + 2 else { return false }
                host = String(decoding: b[5..<end], as: UTF8.self)
            default: reply(8); return true
            }
            let port = Int(b[end]) * 256 + Int(b[end + 1])
            guard PortForward.validHost(host), port > 0 else { reply(4); return true }
            toSSH.removeFirst(end + 2)
            state = .open(host, port, true)
            return true
        }
    }
}
