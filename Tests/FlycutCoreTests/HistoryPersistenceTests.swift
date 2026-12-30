import XCTest
import SQLite3
@testable import FlycutCore

final class HistoryPersistenceTests: XCTestCase {
    func testObsoleteImportMetadataCannotBlockOrBeErasedByHistorySaves() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.sqlite")
        let disk = try SQLiteHistoryRepository(url: url)
        let clip = Clip(id: UUID(), text: "synthetic recoverable text", pasteboardType: "text", sourceAppName: nil, sourceBundleURL: nil, capturedAt: nil, collection: .recent, order: 0)
        try await disk.replaceAll(HistorySnapshot(recent: [clip], favorites: []))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO metadata(key,value) VALUES('migration','malformed-json')", nil, nil, nil), SQLITE_OK)
        let working = try SQLiteHistoryRepository()
        let persistence = HistoryPersistence(destination: disk)
        try await persistence.restore(into: working)
        let restored = try await working.snapshot()
        XCTAssertEqual(restored.recent, [clip])
        let saved = try await persistence.save(restored)
        XCTAssertTrue(saved)
        var query: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT 1 FROM metadata WHERE key='migration' AND value='malformed-json'", -1, &query, nil), SQLITE_OK)
        defer { sqlite3_finalize(query) }
        XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
    }

    func testUnreadableClipsPreventQuitSave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.sqlite")
        let disk = try SQLiteHistoryRepository(url: url)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE clips RENAME TO unavailable", nil, nil, nil), SQLITE_OK)
        let persistence = HistoryPersistence(destination: disk)
        do { try await persistence.restore(into: SQLiteHistoryRepository()); XCTFail("Expected restore to fail") } catch {}
        let saved = try await persistence.save(.init(recent: [], favorites: []))
        XCTAssertFalse(saved)
    }

    func testSuccessfulRestorePermitsSavingAndUnattemptedRestoreDoesNot() async throws {
        let disk = try SQLiteHistoryRepository(), working = try SQLiteHistoryRepository()
        let persistence = HistoryPersistence(destination: disk)
        let before = try await persistence.save(HistorySnapshot(recent: [], favorites: []))
        XCTAssertFalse(before)
        try await persistence.restore(into: working)
        let after = try await persistence.save(HistorySnapshot(recent: [], favorites: []))
        XCTAssertTrue(after)
    }

    func testExternalHistoryChangeCannotBeOverwrittenByStaleQuitSnapshot() async throws {
        let disk = try SQLiteHistoryRepository(), working = try SQLiteHistoryRepository()
        let persistence = HistoryPersistence(destination: disk)
        try await persistence.restore(into: working)
        let recovered = HistorySnapshot(recent: (0..<50).map { index in
            Clip(id: UUID(), text: "Recovered \(index)", pasteboardType: "text", sourceAppName: nil,
                 sourceBundleURL: nil, capturedAt: nil, collection: .recent, order: index)
        }, favorites: [])
        try await disk.replaceAll(recovered)
        let stale = HistorySnapshot(recent: [Clip(id: UUID(), text: "new capture", pasteboardType: "text",
                                                  sourceAppName: nil, sourceBundleURL: nil, capturedAt: nil,
                                                  collection: .recent, order: 0)], favorites: [])

        do {
            _ = try await persistence.save(stale)
            XCTFail("A stale session must not replace history written after restore")
        } catch {
            XCTAssertEqual(error as? HistoryError, .staleSnapshot)
        }
        let final = try await disk.snapshot()
        XCTAssertEqual(final, recovered)
    }
}
