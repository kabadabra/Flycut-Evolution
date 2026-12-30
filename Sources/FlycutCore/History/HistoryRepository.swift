import Foundation

public struct HistorySnapshot: Codable, Equatable, Sendable {
    public var recent: [Clip]
    public var favorites: [Clip]

    public init(recent: [Clip], favorites: [Clip]) {
        self.recent = recent
        self.favorites = favorites
    }
}

public indirect enum HistoryChange: Sendable {
    case insert(Clip)
    case delete(UUID)
    case moveToTop(UUID)
    case clear(CollectionKind)
    case batch([HistoryChange])
}

public protocol HistoryRepository: Sendable {
    func snapshot() async throws -> HistorySnapshot
    func apply(_ change: HistoryChange) async throws -> HistorySnapshot
    /// Runs the synchronous mutation inside the same transaction as its read and write.
    /// Implementations must serialize it with apply and replaceAll.
    func update(_ body: @Sendable (inout HistorySnapshot) throws -> Void) async throws -> HistorySnapshot
    func replaceAll(_ snapshot: HistorySnapshot) async throws
}

public enum HistoryError: Error, Equatable, Sendable {
    case duplicateID
    case missingClip
    case invalidCollection
    case invalidFavorite
    case shortcutInUse
    case invalidFavoriteOrder
    case unsupportedSchema(Int)
    case staleSnapshot
    case database(String)
}
