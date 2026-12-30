import Foundation
import XCTest
import SQLite3
import FlycutCore
@testable import FlycutPlatform

final class CloudSyncStateStoreTests: XCTestCase {
    func testIncrementalSaveSkipsUnchangedRowsAndRollsBackFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CloudSyncStateStore(url: directory.appendingPathComponent("state.json"))
        let old = UUID(), new = UUID()
        var state = try store.save(.init(accountID: "A", ledger: .init(deviceID: "Mac"),
                                         systemFields: [old: Data(repeating: 7, count: 100_000)]))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(store.url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        // Reject any attempt to rewrite the large, unchanged record.
        guard sqlite3_exec(db, """
            CREATE TRIGGER unchanged BEFORE UPDATE ON sync_v1 WHEN OLD.key='field:\(old.uuidString)'
            BEGIN SELECT RAISE(ABORT,'unexpected write'); END;
            CREATE TRIGGER interrupted BEFORE UPDATE ON sync_v1 WHEN OLD.key='header'
            BEGIN SELECT RAISE(ABORT,'interrupted'); END;
            """, nil, nil, nil) == SQLITE_OK else { return XCTFail("Expected a transactional journal") }
        state.systemFields[new] = Data([1, 2])
        XCTAssertThrowsError(try store.save(state))
        XCTAssertNil(try store.load()?.systemFields[new])
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER interrupted", nil, nil, nil), SQLITE_OK)
        try store.save(state)
        XCTAssertEqual(try store.load()?.systemFields, state.systemFields)
    }

    func testOfflineMacCannotResurrectDeletedClipAfterMigrationAndRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CloudSyncStateStore(url: directory.appendingPathComponent("state.json"))
        let clip = Clip(id: UUID(), text: "offline", pasteboardType: "public.utf8-plain-text",
                        sourceAppName: nil, sourceBundleURL: nil, capturedAt: nil, collection: .recent, order: 0)
        let empty = HistorySnapshot(recent: [], favorites: [])
        let local = HistorySnapshot(recent: [clip], favorites: [])
        var macA = CloudSyncDiskState(accountID: "A", ledger: .init(deviceID: "Mac-A"),
                                      systemFields: [clip.id: Data([7])])
        var macB = CloudSyncLedger(deviceID: "Mac-B")
        macA.ledger.recordLocal(local, at: Date(timeIntervalSince1970: 10))
        let stale = macA.ledger.pendingEntries
        let offline = macB.applyRemote(stale, to: empty, at: Date(timeIntervalSince1970: 11))
        macA.ledger.clearPending()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(macA).write(to: store.url)
        var migrated = try store.save(XCTUnwrap(store.load()))
        migrated.ledger.recordLocal(empty, at: Date(timeIntervalSince1970: 12))
        try store.save(migrated)
        var restarted = try XCTUnwrap(store.load())
        XCTAssertEqual(restarted.ledger.pendingIDs, [clip.id])
        XCTAssertEqual(restarted.systemFields, macA.systemFields)
        let now = Date(timeIntervalSince1970: 13)
        XCTAssertTrue(restarted.ledger.applyRemote(stale, to: empty, at: now).recent.isEmpty)
        XCTAssertTrue(macB.applyRemote(restarted.ledger.pendingEntries, to: offline, at: now).recent.isEmpty)
        restarted.ledger.acknowledge([clip.id])
        try store.save(restarted)
        let final = try XCTUnwrap(store.load())
        XCTAssertTrue(final.ledger.pendingIDs.isEmpty)
        XCTAssertEqual(final.ledger.entries[clip.id], macB.entries[clip.id])
        XCTAssertNotNil(final.ledger.entries[clip.id])
        XCTAssertThrowsError(try store.save(migrated))
        XCTAssertEqual(try store.load()?.ledger, final.ledger)
    }

    func testFailedMigrationLeavesLegacyJournalIntact() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = CloudSyncStateStore(url: directory.appendingPathComponent("state.json"))
        var legacy = CloudSyncDiskState(accountID: "A", ledger: .init(deviceID: "Mac"))
        let id = UUID()
        legacy.ledger.entries[id] = CloudClipEntry(id: UUID(), clip: nil, changedAt: Date(), origin: "Mac")
        let bytes = try JSONEncoder().encode(legacy)
        try bytes.write(to: store.url)
        XCTAssertThrowsError(try store.save(legacy))
        XCTAssertEqual(try Data(contentsOf: store.url), bytes)
    }

    func testPrivateStatePersistsAcrossRestartWithoutWorldReadableFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sync-state.json")
        let store = CloudSyncStateStore(url: url)
        let initial = CloudSyncDiskState(accountID: "synthetic-account", ledger: CloudSyncLedger(deviceID: "Mac-A"))
        try store.save(initial)
        XCTAssertEqual(try store.load()?.accountID, initial.accountID)
        XCTAssertEqual(try store.load()?.ledger, initial.ledger)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        var changed = initial
        changed.lastSuccess = Date(timeIntervalSince1970: 123)
        try store.save(changed)
        XCTAssertEqual(try store.load()?.lastSuccess, changed.lastSuccess)
    }

    func testLegacyJournalAndStaleProgressAfterSnapshotReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CloudSyncStateStore(url: directory.appendingPathComponent("state.json"))
        let legacy = CloudSyncDiskState(accountID: "A", ledger: .init(deviceID: "Mac"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(legacy).write(to: store.url)
        var state = try store.save(XCTUnwrap(store.load()))
        state.lastSuccess = Date(timeIntervalSince1970: 456)
        state.unappliedDownloads = true
        try store.saveProgress(state)
        let progress = try Data(contentsOf: store.progressURL)
        XCTAssertEqual(try store.load()?.unappliedDownloads, true)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.progressURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Simulate interruption between committing a retry and removing the previous progress.
        state.unappliedDownloads = nil
        try store.save(state)
        try progress.write(to: store.progressURL)
        XCTAssertNil(try store.load()?.unappliedDownloads)
        XCTAssertEqual(try store.load()?.lastSuccess, state.lastSuccess)

        try store.save(.init(accountID: "B", ledger: .init(deviceID: "Mac")))
        try progress.write(to: store.progressURL)
        XCTAssertNil(try store.load()?.lastSuccess)
        XCTAssertEqual(try store.load()?.accountID, "B")
    }

    func testCorruptProgressIsReportedWithoutResettingTheJournal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CloudSyncStateStore(url: directory.appendingPathComponent("state.json"))
        try store.save(.init(accountID: "A", ledger: .init(deviceID: "Mac")))
        let snapshot = try Data(contentsOf: store.url)
        try Data("not JSON".utf8).write(to: store.progressURL)
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(try Data(contentsOf: store.url), snapshot)
    }

    func testCorruptStateIsReportedAndNeverSilentlyReset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sync-state.json")
        let store = CloudSyncStateStore(url: url)
        XCTAssertNil(try store.load())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not JSON".utf8).write(to: url)
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(try Data(contentsOf: url), Data("not JSON".utf8))
    }
}
