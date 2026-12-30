import XCTest
import FlycutCore
import FlycutPlatform
@testable import FlycutMac

@MainActor final class AppCoordinatorTests: XCTestCase {
    func testApplyingOrdinarySettingReplacesPreviousPaletteFeedback() async throws {
        let domain = "flycut.synthetic.feedback." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var initial = FlycutSettings(); initial.saveMode = .never
        SettingsStore(defaults: defaults).save(initial)
        let working = try SQLiteHistoryRepository(inMemory: ())
        let app = AppCoordinator(bundleIdentifier: "com.edynamics.flycut.preview", defaultsFactory: { _ in defaults }, repository: working)
        app.model.message = "Copied."
        var draft = app.settings; draft.stickyPalette.toggle()

        let result = try await app.applySettings(draft)
        XCTAssertEqual(result, "Changes applied.")
        XCTAssertEqual(app.settings.stickyPalette, draft.stickyPalette)
    }

    func testApplyingLoginSettingReportsCurrentApprovalAndFailureAfterPreviousPaletteFeedback() async throws {
        let cases: [(LoginItemStatus, String, Bool)] = [
            (.requiresApproval, "Approve Flycut in Login Items Settings.", true),
            (.error("Synthetic failure"), "Login item change failed. Check Login Items Settings.", false),
        ]
        for (status, expected, expectedEnabled) in cases {
            let domain = "flycut.synthetic.login-feedback." + UUID().uuidString
            let defaults = UserDefaults(suiteName: domain)!
            defer { defaults.removePersistentDomain(forName: domain) }
            var initial = FlycutSettings(); initial.saveMode = .never
            SettingsStore(defaults: defaults).save(initial)
            let working = try SQLiteHistoryRepository(inMemory: ())
            let login = LoginItemService(client: LoginItemClient(status: { status }, register: {}, unregister: {}))
            let app = AppCoordinator(bundleIdentifier: "com.edynamics.flycut.preview", defaultsFactory: { _ in defaults }, repository: working, login: login)
            app.model.message = "Copied."
            var draft = app.settings; draft.openAtLogin = true

            let result = try await app.applySettings(draft)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(app.settings.openAtLogin, expectedEnabled)
        }
    }

    func testStartupUsesIsolatedSettingsDomain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let domain = "flycut.synthetic.settings." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: directory) }
        let working = try SQLiteHistoryRepository(inMemory: ())
        var requestedDomains: [String] = []
        let app = AppCoordinator(bundleIdentifier: "com.edynamics.flycut", storageDirectory: directory.appendingPathComponent("new-data"), defaultsFactory: { requestedDomains.append($0); return defaults }, repository: working, confirmRecovery: { _, _ in true })
        app.configure(app.settings)
        defaults.synchronize()
        XCTAssertEqual(requestedDomains, ["com.edynamics.flycut.settings.v3"])
        XCTAssertEqual(AppCoordinator.settingsDomain(for: "com.edynamics.flycut.preview"), "com.edynamics.flycut.preview.settings.v3")
        XCTAssertEqual(AppCoordinator.settingsDomain(for: nil), "com.edynamics.flycut.preview.settings.v3")
    }

    func testApplyingSaveModeKeepsConfiguredCapacityAndBacksUpRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let domain = "flycut.synthetic.recovery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: directory) }
        let disk = try SQLiteHistoryRepository(url: directory.appendingPathComponent("history.sqlite"))
        let saved = HistorySnapshot(recent: (0..<100).map { clip($0) }, favorites: (100..<160).map { clip($0, collection: .favorite) })
        try await disk.replaceAll(saved)
        var initial = FlycutSettings(); initial.saveMode = .never
        SettingsStore(defaults: defaults).save(initial)
        let working = try SQLiteHistoryRepository(inMemory: ())
        let app = AppCoordinator(bundleIdentifier: "com.edynamics.flycut.preview", storageDirectory: directory, defaultsFactory: { _ in defaults }, repository: working, confirmRecovery: { current, saved in
            XCTAssertEqual(current.recent.count, 0); XCTAssertEqual(saved.recent.count, 100); return true
        })
        var draft = app.settings; draft.saveMode = .onQuit
        _ = try await app.applySettings(draft)
        XCTAssertEqual(app.settings.recentCapacity, 40)
        XCTAssertEqual(app.settings.favoriteCapacity, 40)
        let next = try await app.history.capture(clip(200))
        XCTAssertEqual(next.recent.count, 40)
        XCTAssertEqual(next.favorites.count, 40)
        // A later, separate capacity edit remains an explicit user choice.
        var reduced = app.settings; reduced.recentCapacity = 50
        _ = try await app.applySettings(reduced)
        XCTAssertEqual(app.settings.recentCapacity, 50)
    }

    func testSyncedHistoryKeepsConfiguredCapacityBeforeNextCapture() async throws {
        let domain = "flycut.synthetic.synced-capacity." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var initial = FlycutSettings(); initial.saveMode = .never
        SettingsStore(defaults: defaults).save(initial)
        let working = try SQLiteHistoryRepository(inMemory: ())
        let app = AppCoordinator(bundleIdentifier: "com.edynamics.flycut.preview", defaultsFactory: { _ in defaults }, repository: working)
        let synced = HistorySnapshot(recent: (0..<51).map { clip($0) }, favorites: [])

        try await app.acceptSyncedHistory(synced)
        let next = try await app.history.capture(clip(100))

        XCTAssertEqual(app.settings.recentCapacity, 40)
        XCTAssertEqual(SettingsStore(defaults: defaults).load().recentCapacity, 40)
        XCTAssertEqual(next.recent.count, 40)
        XCTAssertEqual(Set(next.recent.dropFirst().map(\.id)), Set(synced.recent.prefix(39).map(\.id)))
    }

    func testSaveNeverSkipsSetupWithoutRestoringClips() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let domain = "flycut.synthetic.established." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: directory) }
        let disk = try SQLiteHistoryRepository(url: directory.appendingPathComponent("history.sqlite"))
        try await disk.replaceAll(HistorySnapshot(recent: [clip(1)], favorites: []))
        var initial = FlycutSettings(); initial.saveMode = .never
        SettingsStore(defaults: defaults).save(initial)
        let working = try SQLiteHistoryRepository(inMemory: ())
        let app = AppCoordinator(bundleIdentifier: "com.edynamics.flycut", storageDirectory: directory, defaultsFactory: { _ in defaults }, repository: working, confirmRecovery: { _, _ in XCTFail("Startup must not recover history"); return false })
        XCTAssertFalse(app.shouldOfferSetup)
        let memory = try await working.snapshot()
        XCTAssertTrue(memory.recent.isEmpty)
        XCTAssertEqual(app.settings.saveMode, .never)
    }

    func testFreshInstallationOffersSetup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let domain = "flycut.synthetic.fresh." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: directory) }
        let working = try SQLiteHistoryRepository(inMemory: ())
        let app = AppCoordinator(bundleIdentifier: "com.edynamics.flycut", storageDirectory: directory.appendingPathComponent("app-data"),
                                 defaultsFactory: { _ in defaults }, repository: working)

        XCTAssertTrue(app.shouldOfferSetup)
    }
    private func clip(_ index: Int, collection: CollectionKind = .recent) -> Clip {
        Clip(id: UUID(), text: "Synthetic \(index)", pasteboardType: "text", sourceAppName: nil, sourceBundleURL: nil, capturedAt: nil, collection: collection, order: index)
    }
}
