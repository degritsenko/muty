import Foundation
import CommonCrypto
import SecureCRTSupport

// PROTOCOL.key: libssh's OpenSSH exporter resets the comment and bcrypt cost.
// Keep the original key/comment bytes. libssh verifies both private keys.
struct OpenSSHKeyContainer {
    private static let magic = Data("openssh-key-v1\0".utf8)
    private let cipher: String
    private let kdf: Data
    private let options: Data
    let publicBlob: Data
    private let payload: Data
    var protected: Bool { cipher != "none" }

    init(_ text: String) throws {
        let lines = text.split(whereSeparator: \.isNewline)
        let invalid = MutyError("Invalid OpenSSH private key.")
        guard lines.first == "-----BEGIN OPENSSH PRIVATE KEY-----",
              lines.last == "-----END OPENSSH PRIVATE KEY-----",
              let bytes = Data(base64Encoded: lines.dropFirst().dropLast().joined()),
              bytes.starts(with: Self.magic) else { throw invalid }
        var input = bytes.dropFirst(Self.magic.count)
        cipher = String(decoding: try SSHKeyLibrary.readField(&input), as: UTF8.self)
        kdf = try SSHKeyLibrary.readField(&input)
        options = try SSHKeyLibrary.readField(&input)
        guard try SSHKeyLibrary.readUInt32(&input) == 1 else { throw invalid }
        publicBlob = try SSHKeyLibrary.readField(&input)
        payload = try SSHKeyLibrary.readField(&input)
        guard !payload.isEmpty, input.isEmpty else { throw invalid }
    }

    func rewrap(current: String?, new: String?) throws -> String {
        var rounds: UInt32 = 32
        var clear: Data
        if let current {
            var parameters = options
            guard kdf.elementsEqual("bcrypt".utf8) else { throw MutyError("Unsupported OpenSSH key derivation.") }
            let salt = try SSHKeyLibrary.readField(&parameters)
            rounds = UInt32(try SSHKeyLibrary.readUInt32(&parameters))
            guard !salt.isEmpty, rounds > 0, parameters.isEmpty else { throw MutyError("Invalid bcrypt parameters.") }
            clear = try Self.crypt(payload, cipher: cipher, secret: current, salt: salt, rounds: rounds, encrypt: false)
        } else {
            guard !protected, kdf.elementsEqual("none".utf8), options.isEmpty else { throw MutyError("Passphrase required.") }
            clear = Data(payload)
        }
        defer { clear.resetBytes(in: clear.indices) }
        let invalid = MutyError("Cannot verify the OpenSSH key and comment.")
        var fields = clear
        let check = try SSHKeyLibrary.readUInt32(&fields)
        guard try SSHKeyLibrary.readUInt32(&fields) == check else { throw invalid }
        let algorithm = try SSHKeyLibrary.readField(&fields)
        var publicFields = publicBlob
        guard try SSHKeyLibrary.readField(&publicFields) == algorithm else { throw invalid }
        let count: Int
        switch String(decoding: algorithm, as: UTF8.self) {
        case "ssh-rsa": count = 6
        case "ssh-ed25519": count = 2
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521": count = 3
        default: throw MutyError("Unsupported OpenSSH key type.")
        }
        for _ in 0..<count { _ = try SSHKeyLibrary.readField(&fields) }
        _ = try SSHKeyLibrary.readField(&fields) // comment, including non-UTF8 bytes
        guard fields.count <= 16, fields.enumerated().allSatisfy({ Int($0.element) == $0.offset + 1 }) else { throw invalid }
        clear.removeLast(fields.count)
        let block = new == nil ? 8 : 16
        for index in 0..<((block - clear.count % block) % block) { clear.append(UInt8(index + 1)) }
        let random = UInt32.random(in: .min ... .max)
        clear.replaceSubrange(0..<8, with: Self.word(random) + Self.word(random))
        var output = Self.magic
        let body: Data
        if let new {
            let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            output += Self.field(Data("aes256-ctr".utf8))
            output += Self.field(Data("bcrypt".utf8))
            output += Self.field(Self.field(salt) + Self.word(rounds))
            body = try Self.crypt(clear, cipher: "aes256-ctr", secret: new, salt: salt, rounds: rounds, encrypt: true)
        } else {
            output += Self.field(Data("none".utf8)) + Self.field(Data("none".utf8)) + Self.field(Data())
            body = clear
        }
        output += Self.word(1) + Self.field(publicBlob) + Self.field(body)
        let base64 = output.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n" + base64 + "\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private static func word(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func field(_ value: Data) -> Data { word(UInt32(value.count)) + value }

    private static func crypt(_ input: Data, cipher: String, secret: String, salt: Data,
                              rounds: UInt32, encrypt: Bool) throws -> Data {
        let keyLength: Int
        switch cipher {
        case "aes128-ctr", "aes128-cbc": keyLength = 16
        case "aes192-ctr", "aes192-cbc": keyLength = 24
        case "aes256-ctr", "aes256-cbc": keyLength = 32
        default: throw MutyError("Cannot rewrite this OpenSSH cipher. The key is unchanged.")
        }
        let failure = MutyError("OpenSSH key protection failed.")
        var material = Data(count: keyLength + 16)
        defer { material.resetBytes(in: material.indices) }
        let status = secret.withCString { pass in
            salt.withUnsafeBytes { bytes in
                material.withUnsafeMutableBytes { result in
                    muty_securecrt_bcrypt_pbkdf(pass, secret.utf8.count, bytes.bindMemory(to: UInt8.self).baseAddress,
                        bytes.count, result.bindMemory(to: UInt8.self).baseAddress, result.count, rounds)
                }
            }
        }
        guard status == 0 else { throw failure }
        let ctr = cipher.hasSuffix("-ctr")
        var ref: CCCryptorRef?
        let created = material.withUnsafeBytes { bytes in
            CCCryptorCreateWithMode(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                CCMode(ctr ? kCCModeCTR : kCCModeCBC), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                bytes.baseAddress!.advanced(by: keyLength), bytes.baseAddress!, keyLength, nil, 0, 0,
                CCModeOptions(ctr ? kCCModeOptionCTR_BE : 0), &ref)
        }
        guard created == kCCSuccess, let ref else { throw failure }
        defer { CCCryptorRelease(ref) }
        var output = Data(count: input.count)
        var written = 0
        let result = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { target in
                CCCryptorUpdate(ref, source.baseAddress, source.count, target.baseAddress, target.count, &written)
            }
        }
        guard result == kCCSuccess, written == input.count else { throw failure }
        return output
    }
}
