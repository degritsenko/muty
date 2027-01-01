import Foundation
import CryptoKit
import CommonCrypto
import Darwin

enum ProtectedStorage {
    // An authentication failure can mean either a wrong password or damaged data.
    struct UnlockFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let limit = 64_000_000

    static func load(_ url: URL) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= limit else { throw MutyError("Backup exceeds 64 MB.") }
        let data = try Data(contentsOf: url)
        guard data.count <= limit else { throw MutyError("Backup exceeds 64 MB.") }
        return data
    }

    static func deriveKey(password: String, salt: Data) throws -> SymmetricKey {
        guard !password.isEmpty, password.utf8.count <= 1024, salt.count == 16 else {
            throw MutyError("Invalid master password or backup salt.")
        }
        var output = Data(count: 32)
        let input = Data(password.utf8)
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { pass in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass.bindMemory(to: Int8.self).baseAddress,
                        input.count, saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                        out.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        guard status == kCCSuccess else { throw MutyError("Could not derive backup encryption key.") }
        return SymmetricKey(data: output)
    }

    static func write(_ data: Data, to url: URL) throws {
        // Create a private temporary file before writing any secret bytes.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".muty-backup-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw MutyError("Could not create temporary file.")
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        do { try handle.write(contentsOf: data); try handle.synchronize(); try handle.close() }
        catch { try? handle.close(); throw error }
        guard Darwin.rename(temporary.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
