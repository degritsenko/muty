import Foundation

struct NativeX11 {
    let host: String
    let port: Int
    let screen: Int32
    let cookie: [UInt8]
    let fake: [UInt8]
    var token: String { fake.map { String(format: "%02x", $0) }.joined() }
    static let method = "MIT-MAGIC-COOKIE-1"

    init() throws {
        let config = try SSHNetworking.x11Configuration()
        let display = config.display
        let invalid = MutyError("Unsupported local X11 display.")
        guard let colon = display.lastIndex(of: ":") else { throw invalid }
        let fields = display[display.index(after: colon)...].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), let number = Int(fields[0]), (0...59535).contains(number),
              let index = Int32(fields.count == 2 ? fields[1] : "0"), (0...255).contains(index) else { throw invalid }
        screen = index
        let prefix = String(display[..<colon])
        if prefix.hasPrefix("/") {
            host = prefix + ":" + String(number)
            port = 0
        } else if prefix.isEmpty || prefix == "unix" {
            host = "/tmp/.X11-unix/X" + String(number)
            port = 0
        } else {
            guard ["localhost", "127.0.0.1", "[::1]"].contains(prefix) else { throw invalid }
            host = prefix == "[::1]" ? "::1" : prefix
            port = 6000 + number
        }
        let failure = MutyError("Cannot read X11 authorization from xauth.")
        func xauth(_ arguments: [String]) throws -> String {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: config.xauth)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw failure }
            return String(decoding: data, as: UTF8.self)
        }
        let records = try xauth(["list", display]).split(whereSeparator: \.isNewline)
        let cookies = Set(records.compactMap { record -> String? in
            let parts = record.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3, parts[1] == Self.method, parts[2].utf8.count == 32,
                  parts[2].allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
            return parts[2].lowercased()
        })
        if let value = cookies.first, cookies.count == 1 {
            let hex = Array(value)
            cookie = stride(from: 0, to: 32, by: 2).compactMap { UInt8(String(hex[$0...($0 + 1)]), radix: 16) }
            guard cookie.count == 16 else { throw failure }
        } else if records.isEmpty && port == 0 {
            // XQuartz can run without cookie authorization on its local socket.
            // Still require the per-connection cookie on the SSH channel.
            cookie = []
        } else { throw failure }
        fake = (0..<16).map { _ in UInt8.random(in: 0...255) }
    }

    // Authenticate the remote connection before opening the local display.
    func authorize(_ data: inout Data) throws -> Bool {
        guard data.count >= 12 else { return false }
        let invalid = MutyError("X11 authorization rejected.")
        let little = data[0] == 0x6c
        guard little || data[0] == 0x42 else { throw invalid }
        func word(_ i: Int) -> Int { Int(data[i + (little ? 0 : 1)]) + 256 * Int(data[i + (little ? 1 : 0)]) }
        guard word(2) == 11, word(6) == 18, word(8) == 16 else { throw invalid }
        guard data.count >= 48 else { return false }
        guard data[12..<30].elementsEqual(Self.method.utf8) else { throw invalid }
        var difference: UInt8 = 0
        for i in fake.indices { difference |= fake[i] ^ data[32 + i] }
        guard difference == 0 else { throw invalid }
        if cookie.isEmpty {
            // Strip the authentication name and data, including their padding.
            data.replaceSubrange(12..<48, with: [])
            data.replaceSubrange(6..<10, with: [0, 0, 0, 0])
        } else {
            data.replaceSubrange(32..<48, with: cookie)
        }
        return true
    }
}
