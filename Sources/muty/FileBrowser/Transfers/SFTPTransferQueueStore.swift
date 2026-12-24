import Observation
import CryptoKit
import Foundation
import SQLite3

@MainActor
@Observable
final class SFTPTransferQueueStore {
    @ObservationIgnored private var database: OpaquePointer?
    private(set) var recovered: [SFTPTransfer] = []
    var hasRecoverableTransfers: Bool { recovered.contains(where: \.needsRecovery) }
    @ObservationIgnored private var loadError: Error?
    private let file: URL
    private let encoder = JSONEncoder()

    init(directory: URL, scope: String) {
        let name = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = directory.appendingPathComponent("sftp-queues", isDirectory: true)
        file = folder.appendingPathComponent(name + ".sqlite")
        do {
            // Recover existing transfers immediately, but leave unused scopes off disk.
            var info = stat()
            if lstat(file.path, &info) != 0 && errno == ENOENT { return }
            try openDatabase()
            var obsolete: [UUID] = []
            try statement("SELECT payload FROM transfers ORDER BY rowid") { query in
                let decoder = JSONDecoder()
                while true {
                    let result = sqlite3_step(query)
                    if result == SQLITE_DONE { break }
                    try check(result, expected: SQLITE_ROW)
                    guard let bytes = sqlite3_column_blob(query, 0) else { throw MutyError("Missing transfer record.") }
                    let payload = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
                    let item = try decoder.decode(SFTPTransfer.self, from: payload)
                    if item.needsRecovery { recovered.append(item) }
                    else { obsolete.append(item.id) }
                }
            }
            if !obsolete.isEmpty { try save(updated: [], removed: obsolete) }
        } catch {
            recovered.removeAll()
            loadError = error
        }
    }

    deinit {
        if let database { Self.close(database, file: file, allowRemoval: loadError == nil) }
    }

    // Serialize the last close/unlink with opens, including those in another app instance.
    private nonisolated static func close(_ db: OpaquePointer, file: URL, allowRemoval: Bool) {
        let folder = open(file.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard folder >= 0 else { sqlite3_close(db); return }
        defer { Darwin.close(folder) }
        guard allowRemoval, flock(folder, LOCK_EX | LOCK_NB) == 0 else { sqlite3_close(db); return }

        func isEmpty() -> Bool {
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            return sqlite3_prepare_v2(db, "SELECT 1 FROM transfers LIMIT 1", -1, &query, nil) == SQLITE_OK
                && sqlite3_step(query) == SQLITE_DONE
        }

        // Switching out of WAL requires exclusive access and lets SQLite clean up
        // its own sidecars. Recheck for writes committed while obtaining exclusivity.
        var query: OpaquePointer?
        var persistWAL: Int32 = 0
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persistWAL)
        let exclusive = isEmpty() && sqlite3_prepare_v2(db, "PRAGMA journal_mode = DELETE", -1, &query, nil) == SQLITE_OK
            && sqlite3_step(query) == SQLITE_ROW
            && sqlite3_column_text(query, 0).map { String(cString: $0) } == "delete"
        sqlite3_finalize(query)
        let remove = exclusive && isEmpty()
        guard sqlite3_close(db) == SQLITE_OK, remove else { return }
        _ = unlink(file.path)
    }

    private func openDatabase() throws {
        let folder = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let lock = open(folder.path, O_RDONLY | O_CLOEXEC)
            guard lock >= 0 else { throw MutyError("Cannot open the transfer queue directory.") }
            defer { Darwin.close(lock) }
            guard flock(lock, LOCK_SH) == 0 else { throw MutyError("Cannot lock the transfer queue directory.") }
            try check(sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil))
            try execute("PRAGMA journal_mode = WAL")
            try execute("CREATE TABLE IF NOT EXISTS transfers (id TEXT UNIQUE NOT NULL, payload BLOB NOT NULL)")
        } catch {
            sqlite3_close(database)
            database = nil
            throw error
        }
    }

    func makeQueue() -> SFTPTransferQueue {
        SFTPTransferQueue(recoveryStore: self, loadError: loadError) { [self] updated, removed in
            try save(updated: updated, removed: removed)
        }
    }

    func discardFailures(matching obsolete: (SFTPTransfer) -> Bool) -> [UUID] {
        let ids = recovered.filter(obsolete).map(\.id)
        recovered.removeAll(where: obsolete)
        return ids
    }

    func takeRecovered() -> [SFTPTransfer] {
        let items = recovered
        recovered.removeAll()
        return items
    }

    func returnForRecovery(_ items: [SFTPTransfer]) {
        recovered.append(contentsOf: items.filter { $0.state != .cancelled })
    }

    private func save(updated: [SFTPTransfer], removed: [UUID]) throws {
        if let loadError { throw loadError }
        // Preserve history in the live queue only. Completed rows may already be on disk.
        let removed = removed + updated.compactMap { $0.needsRecovery ? nil : $0.id }
        let updated = updated.filter(\.needsRecovery)
        if database == nil {
            guard !updated.isEmpty else { return }
            try openDatabase()
        }
        try execute("BEGIN IMMEDIATE")
        do {
            if !updated.isEmpty {
                try statement("""
                    INSERT INTO transfers (id, payload) VALUES (?1, ?2)
                    ON CONFLICT(id) DO UPDATE SET payload = excluded.payload
                    """) { query in
                    for item in updated {
                        try bind(item.id, to: query)
                        let payload = try encoder.encode(item)
                        try payload.withUnsafeBytes { bytes in
                            try check(sqlite3_bind_blob(query, 2, bytes.baseAddress, Int32(bytes.count), Self.transient))
                        }
                        try stepAndReset(query)
                    }
                }
            }
            if !removed.isEmpty {
                try statement("DELETE FROM transfers WHERE id = ?1") { query in
                    for id in removed {
                        try bind(id, to: query)
                        try stepAndReset(query)
                    }
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bind(_ id: UUID, to query: OpaquePointer) throws {
        try check(sqlite3_bind_text(query, 1, id.uuidString, -1, Self.transient))
    }

    private func stepAndReset(_ query: OpaquePointer) throws {
        try check(sqlite3_step(query), expected: SQLITE_DONE)
        try check(sqlite3_reset(query))
    }

    private func statement(_ sql: String, body: (OpaquePointer) throws -> Void) throws {
        var query: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &query, nil))
        guard let query else { throw MutyError("Could not prepare transfer queue statement.") }
        defer { sqlite3_finalize(query) }
        try body(query)
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil))
    }

    private func check(_ result: Int32, expected: Int32 = SQLITE_OK) throws {
        guard result == expected else {
            let message = sqlite3_errmsg(database).map { String(cString: $0) } ?? "SQLite error \(result)."
            throw MutyError(message)
        }
    }
}
