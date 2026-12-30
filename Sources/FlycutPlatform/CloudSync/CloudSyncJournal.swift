import Foundation
import FlycutCore
import SQLite3

/// One connection per operation. Keep SQLite's rollback journal so a closed
/// staging database can be atomically installed as a single file.
final class CloudSyncJournal {
    private struct Header: Codable {
        var state: CloudSyncDiskState
        let entryCount: Int
        let fieldCount: Int
    }

    enum Failure: Error { case database(Int32, Int), invalidJournal, staleSnapshot }

    private let db: OpaquePointer

    init(_ url: URL) throws {
        var handle: OpaquePointer?
        // SQLite NOFOLLOW also rejects the /var alias in macOS temporary paths.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { throw Failure.invalidJournal }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + url.lastPathComponent
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let handle else {
            let code = sqlite3_extended_errcode(handle)
            sqlite3_close(handle)
            throw Failure.database(code, #line)
        }
        db = handle
    }

    deinit { sqlite3_close(db) }

    private func failure(line: Int = #line) -> Failure {
        .database(sqlite3_extended_errcode(db), line)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure()
        }
        return statement
    }

    private func blob(_ statement: OpaquePointer, _ column: Int32) throws -> Data {
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB else { throw Failure.invalidJournal }
        let length = Int(sqlite3_column_bytes(statement, column))
        if length == 0 { return Data() }
        guard let bytes = sqlite3_column_blob(statement, column) else { throw failure() }
        return Data(bytes: bytes, count: length)
    }

    private func header() throws -> Header {
        let query = try prepare("SELECT value FROM sync_v1 WHERE key='header'")
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { throw Failure.invalidJournal }
        let header = try JSONDecoder().decode(Header.self, from: blob(query, 0))
        guard header.state.snapshotID != nil else { throw Failure.invalidJournal }
        return header
    }

    func load() throws -> CloudSyncDiskState {
        try execute("BEGIN")
        defer { try? execute("ROLLBACK") }
        let metadata = try header()
        var state = metadata.state
        var entries: [UUID: CloudClipEntry] = [:]
        let query = try prepare("SELECT key,value FROM sync_v1 WHERE key!='header'")
        defer { sqlite3_finalize(query) }
        let decoder = JSONDecoder()
        var result = sqlite3_step(query)
        while result == SQLITE_ROW {
            guard let name = sqlite3_column_text(query, 0) else { throw Failure.invalidJournal }
            let key = String(cString: name)
            guard let id = UUID(uuidString: String(key.dropFirst(6))) else { throw Failure.invalidJournal }
            let data = try blob(query, 1)
            if key.hasPrefix("entry:") {
                let entry = try decoder.decode(CloudClipEntry.self, from: data)
                guard entry.id == id else { throw Failure.invalidJournal }
                entries[id] = entry
            } else if key.hasPrefix("field:") {
                state.systemFields[id] = data
            } else { throw Failure.invalidJournal }
            result = sqlite3_step(query)
        }
        guard result == SQLITE_DONE, entries.count == metadata.entryCount,
              state.systemFields.count == metadata.fieldCount,
              state.ledger.pendingIDs.isSubset(of: entries.keys) else { throw Failure.invalidJournal }
        state.ledger.entries = entries
        return state
    }

    func save(_ state: CloudSyncDiskState, replacing previous: CloudSyncDiskState?) throws {
        // Several archived CloudKit records fit per page at this size.
        if previous == nil { try execute("PRAGMA page_size=8192") }
        try execute("BEGIN IMMEDIATE")
        defer { if sqlite3_get_autocommit(db) == 0 { try? execute("ROLLBACK") } }
        if let previous {
            guard try header().state.snapshotID == previous.snapshotID else { throw Failure.staleSnapshot }
        } else {
            try execute("CREATE TABLE sync_v1 (key TEXT PRIMARY KEY NOT NULL, value BLOB NOT NULL)")
        }
        let put = try prepare("INSERT INTO sync_v1 VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
        defer { sqlite3_finalize(put) }
        let remove = try prepare("DELETE FROM sync_v1 WHERE key=?")
        defer { sqlite3_finalize(remove) }
        func write(_ key: String, _ value: Data?) throws {
            let statement = value == nil ? remove : put
            defer { sqlite3_reset(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK else { throw failure() }
            if let value {
                let status = value.isEmpty ? sqlite3_bind_zeroblob(statement, 2, 0) : value.withUnsafeBytes {
                    sqlite3_bind_blob64(statement, 2, $0.baseAddress, UInt64($0.count), transient)
                }
                guard status == SQLITE_OK else { throw failure() }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
        }
        let encoder = JSONEncoder()
        let entries = state.ledger.entries
        for (id, entry) in entries where previous?.ledger.entries[id] != entry {
            try write("entry:" + id.uuidString, encoder.encode(entry))
        }
        for (id, fields) in state.systemFields where previous?.systemFields[id] != fields {
            try write("field:" + id.uuidString, fields)
        }
        if let previous {
            for id in previous.ledger.entries.keys where entries[id] == nil { try write("entry:" + id.uuidString, nil) }
            for id in previous.systemFields.keys where state.systemFields[id] == nil { try write("field:" + id.uuidString, nil) }
        }
        var header = Header(state: state, entryCount: entries.count, fieldCount: state.systemFields.count)
        header.state.ledger.entries = [:]
        header.state.systemFields = [:]
        try write("header", encoder.encode(header))
        try execute("COMMIT")
    }
}
