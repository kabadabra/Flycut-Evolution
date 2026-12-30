import AppKit
import XCTest
import FlycutCore
@testable import FlycutMac

@MainActor final class PaletteSearchTests: XCTestCase {
    private func clip(_ text: String, favorite: Bool = false, rank: Int = 0) -> Clip {
        Clip(id: UUID(), text: text, pasteboardType: "text", sourceAppName: nil, sourceBundleURL: nil, capturedAt: nil,
             collection: favorite ? .favorite : .recent, order: rank)
    }
    func testLeavingSearchWithUnchangedQueryKeepsGroupedResultsAndSelection() async {
        let model = PaletteModel()
        let styled = clip("Styled sample"), second = clip("Styled text")
        model.updateSnapshot(.init(recent: [styled, second, clip("Styled sample"), clip("Other")], favorites: []))
        model.selection.query = "sty"
        await model.searchTask?.value
        model.selection.select(second.id)
        let matches = model.visibleClips.map(\.id)
        XCTAssertEqual(Set(matches), [styled.id, second.id])

        // Ending field editing can commit the same value again.
        model.selection.query = "sty"
        XCTAssertEqual(model.visibleClips.map(\.id), matches)
        XCTAssertEqual(model.selection.selected?.id, second.id)
        XCTAssertEqual(model.selection.copyCount(for: styled.id), 2)
        model.selection.query = "other"
        XCTAssertTrue(model.visibleClips.isEmpty)
        await model.searchTask?.value
        XCTAssertEqual(model.visibleClips.map(\.text), ["Other"])
    }

    func testTabLeavesSearchEditorAndEnablesListCommands() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let editor = NSTextView(frame: window.contentView!.bounds)
        window.contentView?.addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        let model = PaletteModel()
        var actions: [PaletteCommand] = []
        model.perform = { actions.append($0) }
        let keyboard = PaletteKeyboard(model: model) { $0 === window }
        defer { withExtendedLifetime(keyboard) {} }
        func send(_ key: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            NSApp.sendEvent(event)
        }
        try send("\t", code: 48)
        XCTAssertFalse(window.firstResponder is NSTextView)
        try send("j", code: 38)
        XCTAssertEqual(actions, [.next])
    }

    func testNewerSearchWinsAfterQuerySnapshotAndFilterChanges() async {
        let model = PaletteModel()
        let a = clip("Alpha"), b = clip("Beta"), f = clip("Beta favorite", favorite: true)
        model.searchProvider = { query, clips in
            try? await Task.sleep(for: .milliseconds(query == "Alpha" ? 400 : 5))
            return ClipSearch.search(query, in: clips)
        }
        model.updateSnapshot(.init(recent: [a,b], favorites: [f]))
        model.selection.query = "Alpha"
        try? await Task.sleep(for: .milliseconds(150))
        model.selection.query = "Beta"
        model.selection.collection = .favorite
        await model.searchTask?.value
        XCTAssertEqual(model.visibleClips.map(\.id), [f.id])
        try? await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(model.visibleClips.map(\.id), [f.id])
        model.updateSnapshot(.init(recent: [], favorites: []))
        await model.searchTask?.value
        XCTAssertTrue(model.visibleClips.isEmpty)
    }
    func testCompactFavoritesAreAdditionalToRecentPreview() async {
        let model = PaletteModel()
        var settings = FlycutSettings(); settings.menuPreviewCount = 2; model.apply(settings)
        let recents = (0..<4).map { clip("recent \($0)", rank: $0) }
        let favorites = (0..<8).map { clip("favorite \($0)", favorite: true, rank: $0) }
        model.updateSnapshot(.init(recent: recents, favorites: favorites))
        XCTAssertEqual(model.visibleClips.count, 7)
        model.selection.collection = .favorite
        XCTAssertEqual(model.visibleClips.count, 8)
        model.selection.collection = .recent; model.selection.query = "favorite"
        await model.searchTask?.value
        XCTAssertEqual(model.visibleClips.count, 8)
    }
    func testDismissalRejectsInFlightSearchAndPreservesSelectionWhenStillMatched() async {
        let model = PaletteModel()
        let a = clip("note Alpha"), b = clip("note Beta")
        model.updateSnapshot(.init(recent: [a,b], favorites: [])); model.selection.select(b.id)
        model.selection.query = "note"
        await model.searchTask?.value
        XCTAssertEqual(model.selection.selectedID, b.id)
        model.selection.query = "Alpha"; model.cancelPresentation()
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(model.isSearching)
        model.updateSnapshot(.init(recent: [a,b], favorites: []))
        XCTAssertNil(model.searchTask, "Closed palettes must not restart a stale search after capture")
        model.preparePresentation()
        XCTAssertEqual(model.selection.query, "")
        XCTAssertEqual(model.visibleClips.map(\.id), [a.id,b.id])
    }
    func testFilteredReorderControlsUseFullManualOrder() async {
        let model = PaletteModel()
        let a = clip("first", favorite: true), b = clip("middle", favorite: true, rank: 1), c = clip("last", favorite: true, rank: 2)
        model.updateSnapshot(.init(recent: [], favorites: [a,b,c]))
        model.selection.collection = .favorite; model.selection.query = "middle"
        await model.searchTask?.value
        XCTAssertEqual(model.visibleClips.map(\.id), [b.id])
        XCTAssertTrue(model.canMoveFavorite(b.id, offset: -1)); XCTAssertTrue(model.canMoveFavorite(b.id, offset: 1))
        XCTAssertFalse(model.canMoveFavorite(a.id, offset: -1)); XCTAssertFalse(model.canMoveFavorite(c.id, offset: 1))
    }

}
