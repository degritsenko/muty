import Foundation

struct PortForward: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case local, remote, socks
        var id: String { rawValue }
        var defaultListenPort: Int { self == .socks ? 1080 : 8080 }
        var title: String { switch self { case .local: return "Local"; case .remote: return "Remote"; case .socks: return "SOCKS" } }
    }
    var name: String?
    var enabled: Bool?
    var id = UUID()
    var kind: Kind = .local
    var bindAddress = "127.0.0.1"
    var listenPort = Kind.local.defaultListenPort
    var destinationHost = "localhost"
    var destinationPort = 80

    mutating func suggestListenPort(among rules: [PortForward]) {
        let used = Set(rules.filter {
            $0.id != id && $0.enabled != false && ($0.kind == .remote) == (kind == .remote)
        }.map(\.listenPort))
        listenPort = kind.defaultListenPort
        while used.contains(listenPort), listenPort < 65535 { listenPort += 1 }
    }

    var listenerKey: String {
        let scope = kind == .remote ? "remote" : "local"
        return "\(scope):\(bindAddress):\(listenPort)"
    }

    static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:%").contains($0)
        } && !host.hasPrefix("-")
    }
    static func address(_ host: String) -> String { host.contains(":") ? "[\(host)]" : host }
    func route(server: String) -> String {
        let server = "SSH server (\(server.isEmpty ? "session host" : server))"
        let listener = "\(Self.address(bindAddress)):\(listenPort)"
        let destination = "\(Self.address(destinationHost)):\(destinationPort)"
        switch kind {
        case .local: return "This Mac \(listener) → \(server) → \(destination)"
        case .remote: return "\(server) \(listener) → This Mac → \(destination)"
        case .socks: return "Apps → This Mac \(listener) (SOCKS5) → \(server) → requested destination"
        }
    }
    func validate() throws {
        guard enabled != false else { return }
        guard Self.validHost(bindAddress), (1...65535).contains(listenPort) else {
            throw MutyError("Enter a valid bind address and listening port (1–65535).")
        }
        guard kind != .socks else { return }
        guard Self.validHost(destinationHost), (1...65535).contains(destinationPort) else {
            throw MutyError("Enter a destination hostname/IP and port (1–65535).")
        }
    }
}

enum SSHNetworking {
    static var knownHostsFile: URL { ProfileStore().directory.appendingPathComponent("known_hosts") }

    static func x11Configuration() throws -> (display: String, xauth: String) {
        let environment = ProcessInfo.processInfo.environment
        var display = environment["DISPLAY"] ?? ""
        if display.isEmpty || display == "muty:0" {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["getenv", "DISPLAY"]
            process.standardOutput = output; process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            display = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if display.isEmpty, FileManager.default.fileExists(atPath: "/tmp/.X11-unix/X0") { display = ":0" }
        guard !display.isEmpty, display != "muty:0" else {
            throw MutyError("No X11 display found. Start your X11 server and make DISPLAY available before connecting.")
        }
        let paths = (environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/xauth" }
            + ["/opt/X11/bin/xauth", "/usr/X11/bin/xauth", "/usr/bin/xauth", "/opt/homebrew/bin/xauth", "/usr/local/bin/xauth"]
        guard let xauth = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw MutyError("X11 forwarding requires xauth. Install it with your X11 server.")
        }
        return (display, xauth)
    }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
