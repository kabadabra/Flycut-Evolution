import CloudKit
import Foundation
import Darwin
import FlycutCore

public struct CloudSyncDiskState: Codable, Sendable {
    public let accountID: String
    public var ledger: CloudSyncLedger
    public var engineState: CKSyncEngine.State.Serialization?
    public var systemFields: [UUID: Data]
    public var lastSuccess: Date?
    public var unappliedDownloads: Bool?
    var snapshotID: UUID? // Absent in pre-checkpoint journals.

    public init(accountID: String, ledger: CloudSyncLedger,
                engineState: CKSyncEngine.State.Serialization? = nil,
                systemFields: [UUID: Data] = [:], lastSuccess: Date? = nil) {
        self.accountID = accountID
        self.ledger = ledger
        self.engineState = engineState
        self.systemFields = systemFields
        self.lastSuccess = lastSuccess
        self.unappliedDownloads = nil
    }
}

public struct CloudSyncStateStore: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    private struct Progress: Codable {
        let snapshotID: UUID
        let engineState: CKSyncEngine.State.Serialization?
        let lastSuccess: Date?
        let unappliedDownloads: Bool?
    }

    var progressURL: URL { url.appendingPathExtension("progress") }

    // Preserve the original pathname so older binaries fail closed instead of
    // silently starting a second journal from an obsolete CloudKit cursor.
    private func isDatabase() throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.read(upToCount: 16) == Data("SQLite format 3\0".utf8)
    }

    public func load() throws -> CloudSyncDiskState? {
        let database: Bool
        do { database = try isDatabase() }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        var state = database ? try CloudSyncJournal(url).load()
                             : try JSONDecoder().decode(CloudSyncDiskState.self, from: Data(contentsOf: url))
        guard let id = state.snapshotID else { return state }
        let progress: Progress
        do { progress = try JSONDecoder().decode(Progress.self, from: Data(contentsOf: progressURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return state }
        // A crash after replacing the journal can leave the previous checkpoint behind.
        guard progress.snapshotID == id else { return state }
        state.engineState = progress.engineState
        state.lastSuccess = progress.lastSuccess
        state.unappliedDownloads = progress.unappliedDownloads
        return state
    }

    @discardableResult
    public func save(_ state: CloudSyncDiskState) throws -> CloudSyncDiskState {
        try save(state, replacing: load())
    }

    func save(_ state: CloudSyncDiskState, replacing previous: CloudSyncDiskState?) throws -> CloudSyncDiskState {
        if let id = state.snapshotID, id != previous?.snapshotID { throw CloudSyncJournal.Failure.staleSnapshot }
        var snapshot = state
        snapshot.snapshotID = UUID()
        if let previous, try isDatabase() {
            try CloudSyncJournal(url).save(snapshot, replacing: previous)
        } else {
            // Leave the original JSON and its progress intact until a complete
            // transaction has been closed and read back successfully.
            try replaceFile(at: url) { temporary in
                try CloudSyncJournal(temporary).save(snapshot, replacing: nil)
                let check = try CloudSyncJournal(temporary).load()
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                guard check.ledger == snapshot.ledger, check.systemFields == snapshot.systemFields,
                      check.accountID == snapshot.accountID, check.snapshotID == snapshot.snapshotID,
                      check.lastSuccess == snapshot.lastSuccess, check.unappliedDownloads == snapshot.unappliedDownloads,
                      try encoder.encode(check.engineState) == encoder.encode(snapshot.engineState) else {
                    throw CloudSyncJournal.Failure.invalidJournal
                }
            }
        }
        // Best effort only. The new snapshot ID already invalidates old progress.
        _ = Darwin.unlink(progressURL.path)
        return snapshot
    }

    /// Only for cursor and status events. Ledger and record changes require a full save.
    func saveProgress(_ state: CloudSyncDiskState) throws {
        guard let id = state.snapshotID else { throw CloudSyncError.notPrepared }
        let progress = Progress(snapshotID: id, engineState: state.engineState,
                                lastSuccess: state.lastSuccess, unappliedDownloads: state.unappliedDownloads)
        try replaceFile(at: progressURL) { temporary in
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.write(contentsOf: JSONEncoder().encode(progress))
            try handle.synchronize()
        }
    }

    private func replaceFile(at url: URL, write: (URL) throws -> Void) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CloudRecordError.unableToWriteAsset }
        Darwin.close(descriptor)
        do {
            try write(temporary)
            guard Darwin.rename(temporary.path, url.path) == 0 else {
                throw CloudRecordError.unableToWriteAsset
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
