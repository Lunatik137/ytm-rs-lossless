import XCTest
@testable import YtmRsLossless

final class LoginCredentialsTests: XCTestCase {
    private final class Storage: LoginSecretStorage {
        var values: [LoginProvider: String] = [:]
        var locked = false
        var dropWrites = false

        func read(_ provider: LoginProvider) throws -> String? {
            if locked { throw CocoaError(.fileReadNoPermission) }
            return values[provider]
        }

        func write(_ value: String, for provider: LoginProvider) throws {
            if !dropWrites { values[provider] = value }
        }

        func delete(_ provider: LoginProvider) throws {
            if locked { throw CocoaError(.fileWriteNoPermission) }
            values[provider] = nil
        }
    }

    private func makeStore(_ storage: Storage) -> LoginCredentials {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return LoginCredentials(defaults: defaults, storage: storage)
    }

    func testMigratesBothProvidersAndRestoresFromSecureStorage() throws {
        let storage = Storage()
        let store = makeStore(storage)
        for provider in LoginProvider.allCases {
            store.defaults.set("legacy", forKey: provider.rawValue)
            XCTAssertEqual(try store.restore(provider), "legacy")
            XCTAssertNil(store.defaults.string(forKey: provider.rawValue))
            XCTAssertEqual(storage.values[provider], "legacy")
            try store.save("new", for: provider)
            XCTAssertEqual(try store.restore(provider), "new")
            XCTAssertNil(store.defaults.object(forKey: provider.rawValue))
        }
    }

    func testInterruptedMigrationPrefersVerifiedCredential() throws {
        let storage = Storage()
        let store = makeStore(storage)
        store.defaults.set("old", forKey: LoginProvider.spotify.rawValue)
        storage.values[.spotify] = "current"
        XCTAssertEqual(try store.restore(.spotify), "current")
        XCTAssertNil(store.defaults.object(forKey: LoginProvider.spotify.rawValue))
    }

    func testUnverifiedMigrationRetainsLegacyValueUntilRetry() throws {
        let storage = Storage()
        let store = makeStore(storage)
        store.defaults.set("legacy", forKey: LoginProvider.youtube.rawValue)
        storage.dropWrites = true
        XCTAssertThrowsError(try store.restore(.youtube))
        XCTAssertEqual(store.defaults.string(forKey: LoginProvider.youtube.rawValue), "legacy")
        storage.dropWrites = false
        XCTAssertEqual(try store.restore(.youtube), "legacy")
    }

    func testLockedStorageCannotOverwriteOrResurrectSignedOutAccount() throws {
        let storage = Storage()
        let store = makeStore(storage)
        try store.save("one", for: .spotify)
        try store.save("two", for: .youtube)
        storage.locked = true
        XCTAssertThrowsError(try store.restore(.spotify))
        XCTAssertThrowsError(try store.remove(.spotify))
        XCTAssertTrue(store.defaults.bool(forKey: LoginProvider.spotify.pendingDeletion))
        storage.locked = false
        XCTAssertNil(try store.restore(.spotify))
        XCTAssertNil(storage.values[.spotify])
        XCTAssertEqual(try store.restore(.youtube), "two")
        XCTAssertFalse(store.defaults.bool(forKey: LoginProvider.spotify.pendingDeletion))
    }

    func testLogoutMatchesOnlyProviderDomains() {
        XCTAssertTrue(LoginProvider.spotify.owns(".open.spotify.com"))
        XCTAssertFalse(LoginProvider.spotify.owns("notspotify.com"))
        XCTAssertTrue(LoginProvider.youtube.owns("accounts.google.com"))
        XCTAssertTrue(LoginProvider.youtube.owns("music.youtube.com"))
        XCTAssertFalse(LoginProvider.youtube.owns("google.com.example.org"))
        XCTAssertFalse(LoginProvider.youtube.owns("spotify.com"))
    }
}
