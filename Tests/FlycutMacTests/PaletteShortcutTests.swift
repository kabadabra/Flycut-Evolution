import AppKit
import XCTest
import FlycutCore
@testable import FlycutMac

@MainActor final class PaletteShortcutTests: XCTestCase {
    func testPlainPasteRequiresOptionReturnAndAVisibleTextRow() throws {
        XCTAssertTrue(PaletteKeyboard.isPlainPaste(keyCode: 36, modifiers: .option))
        XCTAssertTrue(PaletteKeyboard.isPlainPaste(keyCode: 76, modifiers: [.option, .numericPad]))
        XCTAssertFalse(PaletteKeyboard.isPlainPaste(keyCode: 36, modifiers: []))
        XCTAssertFalse(PaletteKeyboard.isPlainPaste(keyCode: 36, modifiers: [.option, .command]))
        XCTAssertFalse(PaletteKeyboard.isPlainPaste(keyCode: 51, modifiers: .option))
        let model = PaletteModel()
        let file = Clip(id: UUID(), text: "file", pasteboardType: "file", sourceAppName: nil,
                        sourceBundleURL: nil, capturedAt: nil, collection: .recent, order: 0,
                        files: [try ClipFile(url: URL(fileURLWithPath: "/tmp/example"))])
        model.selection.update(.init(recent: [file], favorites: []))
        model.perform = { _ in XCTFail("Unexpected paste") }
        model.handlePlainRowClick(file.id)
        model.handlePlainRowClick(UUID())
    }

    func testVisibleAndHiddenFavoriteActivationUseDifferentBindings() {
        let model = PaletteModel()
        let favorite = Clip(id: UUID(), text: "favorite", pasteboardType: "text", sourceAppName: nil, sourceBundleURL: nil,
                            capturedAt: nil, collection: .favorite, order: 0, favoriteMetadata: .init(shortcut: 1, rank: 0))
        let recent = Clip(id: UUID(), text: "recent", pasteboardType: "text", sourceAppName: nil, sourceBundleURL: nil,
                          capturedAt: nil, collection: .recent, order: 0)
        model.selection.update(.init(recent: [recent], favorites: [favorite]))
        model.selection.query = "recent"
        model.selection.setSearchResults([recent])
        var actions: [PaletteCommand] = []; model.perform = { actions.append($0) }
        model.activateVisibleNumber(1)
        model.activateFavoriteSlot(1)
        XCTAssertEqual(actions, [.activateID(recent.id), .activateID(favorite.id)])
        XCTAssertEqual(model.selection.query, "recent")
        XCTAssertNil(PaletteKeyboard.modifiedDigit(key: "1", modifiers: []))
        XCTAssertEqual(PaletteKeyboard.modifiedDigit(key: "1", modifiers: .command), .visible(1))
        XCTAssertEqual(PaletteKeyboard.modifiedDigit(key: "1", modifiers: [.command,.option]), .favorite(1))
    }
    func testConflictingOrMissingFavoriteShortcutDoesNotPaste() {
        let model = PaletteModel()
        let favorites = (0..<2).map { Clip(id: UUID(), text: "text", pasteboardType: "text", sourceAppName: nil,
            sourceBundleURL: nil, capturedAt: nil, collection: .favorite, order: $0, favoriteMetadata: .init(shortcut: 1, rank: $0)) }
        model.selection.update(.init(recent: [], favorites: favorites))
        var actions: [PaletteCommand] = []; model.perform = { actions.append($0) }
        model.activateFavoriteSlot(1); model.activateFavoriteSlot(2); model.activateVisibleNumber(9)
        XCTAssertTrue(actions.isEmpty)
        XCTAssertNotNil(model.message)
    }
}
