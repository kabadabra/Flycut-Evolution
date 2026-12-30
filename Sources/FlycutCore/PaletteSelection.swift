import Foundation

public struct PaletteSelection: Sendable {
    public var query = "" {
        didSet {
            guard query != oldValue else { return }
            searchClips = nil
            if query.isEmpty { reconcile() }
        }
    }
    public var collection = CollectionKind.recent { didSet { searchClips = nil; if query.isEmpty { reconcile() } } }
    public var wraparound = false
    public private(set) var selectedID: UUID?
    public private(set) var snapshotRevision = UUID()
    private var snapshot = HistorySnapshot(recent: [], favorites: [])
    private var visibleRecents: [Clip] = []
    private var groupedCounts: [UUID: Int] = [:]
    public var hasGroupedCopies: Bool { collection == .recent && !groupedCounts.isEmpty }
    public func copyCount(for id: UUID) -> Int { groupedCounts[id] ?? 1 }
    public func collectionForExport(includingCopies: Bool = false) -> [Clip] {
        if collection == .favorite { return snapshot.favorites }
        return includingCopies ? snapshot.recent : visibleRecents
    }
    private struct RecentTextKey: Hashable {
        let text: Data
        let formattedRTF: Data?
        let pasteboardType: String
        init(_ clip: Clip) {
            text = Data(clip.text.utf8)
            formattedRTF = clip.formattedRTF
            pasteboardType = clip.pasteboardType
        }
    }
    public init() {}
    private var searchClips: [Clip]?
    public var allClips: [Clip] { snapshot.favorites + snapshot.recent }
    public var filteredSourceClips: [Clip] { collection == .favorite ? snapshot.favorites : snapshot.favorites + visibleRecents }
    public var clips: [Clip] {
        if !query.isEmpty { return searchClips ?? [] }
        return collection == .favorite ? snapshot.favorites : Array(snapshot.favorites.prefix(5)) + visibleRecents
    }
    public func clip(id: UUID) -> Clip? { allClips.first { $0.id == id } }
    public mutating func setSearchResults(_ clips: [Clip]) { searchClips = clips; reconcile() }
    public var selected: Clip? { clips.first { $0.id == selectedID } }
    public mutating func update(_ snapshot: HistorySnapshot) {
        // A deleted representative can reveal an older copy elsewhere in the list.
        var previousGroup: RecentTextKey?
        if let selectedID, groupedCounts[selectedID] != nil,
           !snapshot.favorites.contains(where: { $0.id == selectedID }),
           let clip = visibleRecents.first(where: { $0.id == selectedID }) {
            previousGroup = RecentTextKey(clip)
        }
        self.snapshot = snapshot
        // Recents arrive newest first. Only group the presentation, keeping every stored ID.
        var newest: [RecentTextKey: UUID] = [:]
        groupedCounts = [:]
        visibleRecents = snapshot.recent.filter { clip in
            guard clip.contentKind == .text else { return true }
            let key = RecentTextKey(clip)
            if let id = newest[key] {
                groupedCounts[id, default: 1] += 1
                return false
            }
            newest[key] = clip.id
            return true
        }
        if let previousGroup, let replacement = newest[previousGroup] { selectedID = replacement }
        snapshotRevision = UUID()
        searchClips = nil
        if query.isEmpty { reconcile() }
    }
    public mutating func select(_ id: UUID?) { selectedID = id; reconcile() }
    public mutating func move(_ distance: Int) {
        let list = clips
        guard !list.isEmpty else { selectedID = nil; return }
        let index = (list.firstIndex { $0.id == selectedID } ?? 0) + distance
        let next = wraparound ? ((index % list.count) + list.count) % list.count : min(max(index, 0), list.count - 1)
        selectedID = list[next].id
    }
    public mutating func home() { selectedID = clips.first?.id }
    public mutating func end() { selectedID = clips.last?.id }
    public mutating func selectDigit(_ digit: Int) {
        let index = digit == 0 ? 9 : digit - 1
        if clips.indices.contains(index) { selectedID = clips[index].id }
    }
    private mutating func reconcile() {
        if !clips.contains(where: { $0.id == selectedID }) { selectedID = clips.first?.id }
    }
}

public enum PaletteCommand: Equatable, Sendable {
    case activateID(UUID)
    case activate, activatePlain, dismiss, favorite, switchCollection, exportSelected, exportAll, exportIncludingCopies, delete, next, previous, digit(Int), copyToTop(UUID)
    public static func resolve(keyCode: UInt16, key: String, editingSearch: Bool) -> Self? {
        if keyCode == 53 { return .dismiss }
        if keyCode == 36 || keyCode == 76 { return .activate }
        return resolve(key: key, editingSearch: editingSearch)
    }
    public static func resolve(key: String, editingSearch: Bool) -> Self? {
        if key == "\r" { return .activate }
        if key == "\u{1b}" { return .dismiss }
        guard !editingSearch else { return nil }
        switch key {
        case "j": return .next
        case "k": return .previous
        case "f": return .favorite
        case "F": return .switchCollection
        case "s": return .exportSelected
        case "S": return .exportAll
        case "\u{7f}": return .delete
        default: return key.count == 1 ? Int(key).map(Self.digit) : nil
        }
    }
}
