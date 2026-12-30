import XCTest
@testable import FlycutCore

final class PaletteModelTests: XCTestCase {
    private func clip(_ text: String, _ collection: CollectionKind = .recent) -> Clip {
        Clip(id: UUID(), text: text, pasteboardType: "public.utf8-plain-text", sourceAppName: nil, sourceBundleURL: nil, capturedAt: nil, collection: collection, order: 0)
    }
    func testRecentGroupingPreservesOriginalsAndUsesNewestForNavigationAndSearch() {
        let newest = clip("Alpha"), other = clip("Beta"), favorite = clip("Alpha", .favorite)
        let older = Clip(id: UUID(), text: newest.text, pasteboardType: newest.pasteboardType,
                         sourceAppName: "Another app", sourceBundleURL: nil, capturedAt: nil, collection: .recent, order: 1)
        var state = PaletteSelection()
        state.update(.init(recent: [newest, older, other], favorites: [favorite]))
        XCTAssertEqual(state.allClips, [favorite, newest, older, other])
        XCTAssertEqual(state.clips, [favorite, newest, other])
        state.selectDigit(3)
        XCTAssertEqual(state.selectedID, other.id)
        state.query = "Alpha"
        state.setSearchResults(ClipSearch.search(state.query, in: state.filteredSourceClips).map(\.clip))
        XCTAssertEqual(Set(state.clips.map(\.id)), [favorite.id, newest.id])
        state.query = ""
        state.update(.init(recent: [older, other], favorites: [favorite]))
        XCTAssertEqual(state.clips, [favorite, older, other])
    }

    func testGroupedExportIgnoresSearchAndKeepsFullHistoryAvailable() throws {
        let newest = clip("A"), other = clip("B"), older = clip("A")
        let favorites = [clip("A", .favorite), clip("A", .favorite)]
        var state = PaletteSelection()
        state.update(.init(recent: [newest, other, older], favorites: favorites))
        state.query = "B"
        state.setSearchResults([other])
        XCTAssertTrue(state.hasGroupedCopies)
        XCTAssertEqual(state.collectionForExport(), [newest, other])
        XCTAssertEqual(try ClipExport.make(state.collectionForExport(), assets: []).data, Data("B\nA".utf8))
        XCTAssertEqual(state.collectionForExport(includingCopies: true), [newest, other, older])
        state.collection = .favorite
        XCTAssertFalse(state.hasGroupedCopies)
        XCTAssertEqual(state.collectionForExport(), favorites)
    }

    func testMovingGroupedClipToFavoritesKeepsTheMovedClipSelected() async throws {
        let repository = try SQLiteHistoryRepository()
        let newest = clip("A"), older = clip("A")
        try await repository.replaceAll(.init(recent: [newest, older], favorites: []))
        var state = PaletteSelection()
        state.update(try await repository.snapshot())
        state.update(try await HistoryService(repository: repository).favorite(id: newest.id))
        XCTAssertEqual(state.selectedID, newest.id)
        XCTAssertEqual(state.selected?.collection, .favorite)
        XCTAssertEqual(state.collectionForExport().map(\.id), [older.id])
    }

    func testDeletingGroupedResultRevealsOnlyNextCopyAndKeepsSelection() async throws {
        let repository = try SQLiteHistoryRepository()
        let newest = clip("A"), other = clip("AB"), older = clip("A"), oldest = clip("A")
        let favorite = clip("A", .favorite)
        try await repository.replaceAll(.init(recent: [newest, other, older, oldest], favorites: [favorite]))
        var state = PaletteSelection()
        state.update(try await repository.snapshot())
        state.query = "A"
        state.setSearchResults(state.filteredSourceClips)
        state.select(newest.id)
        XCTAssertEqual(state.copyCount(for: newest.id), 3)
        XCTAssertEqual(state.copyCount(for: favorite.id), 1)
        let after = try await HistoryService(repository: repository).delete(id: newest.id)
        state.update(after)
        state.setSearchResults(state.filteredSourceClips)
        XCTAssertEqual(state.allClips.map(\.id), [favorite.id, other.id, older.id, oldest.id])
        XCTAssertEqual(state.selectedID, older.id)
        XCTAssertEqual(state.copyCount(for: older.id), 2)
    }

    func testGroupingPreservesFormattingTypesFilesAndDifferentTextBeyondPreview() throws {
        let prefix = String(repeating: "a", count: 50)
        func item(_ type: String, rtf: Data? = nil, files: [ClipFile]? = nil) -> Clip {
            Clip(id: UUID(), text: prefix, pasteboardType: type, sourceAppName: nil, sourceBundleURL: nil,
                 capturedAt: nil, collection: .recent, order: 0, formattedRTF: rtf, files: files)
        }
        let file = try ClipFile(url: URL(fileURLWithPath: "/tmp/example"))
        let recent = [item("text"), item("text", rtf: Data([1])), item("other"), clip(prefix + "b"),
                      clip(prefix + "c"), item("file", files: [file]), item("file", files: [file])]
        var state = PaletteSelection()
        state.update(.init(recent: recent, favorites: []))
        XCTAssertEqual(state.clips, recent)
    }

    func testFilteringResetsMissingSelectionAndKeepsStableIdentity() {
        let a = clip("Alpha"), b = clip("Beta"), f = clip("Favorite", .favorite)
        var state = PaletteSelection()
        state.update(HistorySnapshot(recent: [a,b], favorites: [f]))
        state.select(b.id)
        state.query = "ALP"
        state.setSearchResults(ClipSearch.search(state.query, in: state.filteredSourceClips).map(\.clip))
        XCTAssertEqual(state.clips.map(\.id), [a.id])
        XCTAssertEqual(state.selectedID, a.id)
        state.collection = .favorite
        state.setSearchResults([])
        XCTAssertNil(state.selectedID)
        state.query = ""
        XCTAssertEqual(state.selectedID, f.id)
    }
    func testNavigationClampsWrapsAndHandlesEmptyResults() {
        let a = clip("A"), b = clip("B"), c = clip("C")
        var state = PaletteSelection()
        state.update(HistorySnapshot(recent: [a,b,c], favorites: []))
        state.move(-1); XCTAssertEqual(state.selectedID, a.id)
        state.wraparound = true
        state.move(-1); XCTAssertEqual(state.selectedID, c.id)
        state.move(1); XCTAssertEqual(state.selectedID, a.id)
        state.end(); XCTAssertEqual(state.selectedID, c.id)
        state.home(); XCTAssertEqual(state.selectedID, a.id)
        state.selectDigit(2); XCTAssertEqual(state.selectedID, b.id)
        state.selectDigit(9); XCTAssertEqual(state.selectedID, b.id)
        state.query = "missing"; state.move(1); XCTAssertNil(state.selectedID)
    }
    func testEscapeUsesHardwareCodeWhenCharactersAreEmpty() {
        XCTAssertEqual(PaletteCommand.resolve(keyCode: 53, key: "", editingSearch: true), .dismiss)
        XCTAssertEqual(PaletteCommand.resolve(keyCode: 76, key: "", editingSearch: false), .activate)
    }
    func testTypingDoesNotTriggerDestructiveOrLetterCommands() {
        XCTAssertNil(PaletteCommand.resolve(key: "f", editingSearch: true))
        XCTAssertNil(PaletteCommand.resolve(key: "\u{7f}", editingSearch: true))
        XCTAssertEqual(PaletteCommand.resolve(key: "F", editingSearch: false), .switchCollection)
        XCTAssertEqual(PaletteCommand.resolve(key: "f", editingSearch: false), .favorite)
        XCTAssertEqual(PaletteCommand.resolve(key: "S", editingSearch: false), .exportAll)
        XCTAssertEqual(PaletteCommand.resolve(key: "\r", editingSearch: true), .activate)
    }
}
