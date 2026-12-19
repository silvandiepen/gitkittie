import XCTest
import Security
@testable import GitKittieNetworkKeys

/// Real keychain items under a unique service per test. The test runner is unsigned, so it cannot use the shared
/// access group: these tests cover the device-only path, the fallback from a group the build is not entitled to,
/// the plausibility rules and the migration. Writing into the shared group needs a signed app and is checked there.
final class NetworkKeyStoreTests: XCTestCase {
    private var service = ""
    private let openAIKey = "sk-proj-abcdefghijklmnopqrstuvwxyz0123456789"
    private let anthropicKey = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"

    override func setUp() {
        service = "app.hakobs.gitkittie.network.tests." + UUID().uuidString
    }

    override func tearDown() {
        for provider in NetworkKeyProvider.allCases {
            try? deviceStore.remove(for: provider)
        }
    }

    private var deviceStore: NetworkKeyStore {
        NetworkKeyStore(service: service, accessGroup: nil, usesDataProtectionKeychain: false)
    }

    func testSaveLoadRemoveRoundTrip() throws {
        let store = deviceStore
        XCTAssertNil(store.key(for: .openai))
        XCTAssertNil(store.savedReach(for: .openai))

        XCTAssertEqual(try store.save("  \(openAIKey)\n", for: .openai), .thisDeviceOnly)
        XCTAssertEqual(store.key(for: .openai), openAIKey)
        XCTAssertEqual(store.savedReach(for: .openai), .thisDeviceOnly)

        // Saving again replaces the key instead of failing on a duplicate item.
        let other = openAIKey + "2"
        try store.save(other, for: .openai)
        XCTAssertEqual(store.key(for: .openai), other)

        try store.remove(for: .openai)
        XCTAssertNil(store.key(for: .openai))
        // Removing what is not there is not an error.
        XCTAssertNoThrow(try store.remove(for: .openai))
    }

    func testProvidersAreSeparateItems() throws {
        let store = deviceStore
        try store.save(openAIKey, for: .openai)
        try store.save(anthropicKey, for: .anthropic)
        XCTAssertEqual(store.key(for: .openai), openAIKey)
        XCTAssertEqual(store.key(for: .anthropic), anthropicKey)
        XCTAssertNil(store.key(for: .gemini))
        try store.remove(for: .openai)
        XCTAssertEqual(store.key(for: .anthropic), anthropicKey)
    }

    func testImplausibleKeysAreRejectedAndNothingIsStored() {
        let store = deviceStore
        for bad in ["", "   ", "short", "has a space inside the key value 123", String(repeating: "a", count: 600)] {
            XCTAssertThrowsError(try store.save(bad, for: .openai)) {
                XCTAssertEqual($0 as? NetworkKeyError, .implausible(.openai))
            }
        }
        XCTAssertThrowsError(try store.save("sk-ant with spaces 0123456789012345", for: .anthropic))
        XCTAssertThrowsError(try store.save("not.valid.for.anthropic.0123456789", for: .anthropic))
        XCTAssertNil(store.key(for: .openai))
        XCTAssertNil(store.key(for: .anthropic))
    }

    func testPlausibility() {
        XCTAssertTrue(NetworkKeyStore.isPlausible(openAIKey, for: .openai))
        XCTAssertTrue(NetworkKeyStore.isPlausible(anthropicKey, for: .anthropic))
        XCTAssertTrue(NetworkKeyStore.isPlausible("AIzaSyA-abcdefghijklmnopqrstuvwxyz0123456", for: .gemini))
        XCTAssertFalse(NetworkKeyStore.isPlausible("tab\tin it 0123456789", for: .gemini))
        XCTAssertFalse(NetworkKeyStore.isPlausible("naïve-key-0123456789", for: .openai))
    }

    func testBuildWithoutTheSharedGroupFallsBackToThisDevice() throws {
        // The unsigned test runner has no keychain access groups, so the keychain refuses the shared group.
        let store = NetworkKeyStore(service: service, accessGroup: NetworkKeyStore.sharedAccessGroup)
        XCTAssertEqual(store.reachForNewKey(), .thisDeviceOnly)
        XCTAssertEqual(try store.save(openAIKey, for: .openai), .thisDeviceOnly)
        XCTAssertEqual(store.key(for: .openai), openAIKey)
        XCTAssertEqual(store.savedReach(for: .openai), .thisDeviceOnly)
        try store.remove(for: .openai)
        XCTAssertNil(store.key(for: .openai))
    }

    func testReachLabels() {
        XCTAssertEqual(NetworkKeyReach.sharedAcrossApps.label,
                       "Shared with all GitKittie apps on your devices (iCloud Keychain)")
        XCTAssertEqual(NetworkKeyReach.thisDeviceOnly.label, "This device only")
    }

    // MARK: Migration

    private func plantLegacyKeychainItem(_ value: String, service: String, account: String) {
        let status = SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: Data(value.utf8)
        ] as CFDictionary, nil)
        XCTAssertEqual(status, errSecSuccess)
    }

    func testMigrationCopiesVerifiesAndThenDeletesTheOldKeychainItem() throws {
        let legacyService = service + ".legacy"
        plantLegacyKeychainItem(openAIKey, service: legacyService, account: "openai")
        let legacy = LegacyKeySource.keychainItem(service: legacyService, account: "openai")
        let store = deviceStore

        XCTAssertEqual(store.migrate(from: legacy, for: .openai), .moved(.thisDeviceOnly))
        XCTAssertEqual(store.key(for: .openai), openAIKey)
        XCTAssertNil(legacy.read(), "the old item goes only after the copy is verified")
        // Second run: nothing left to move, and the key is untouched.
        XCTAssertEqual(store.migrate(from: legacy, for: .openai), .nothingToMove)
        XCTAssertEqual(store.key(for: .openai), openAIKey)
    }

    func testMigrationFromUserDefaultsClearsThePlaintextKey() throws {
        let suite = "gitkittie.network.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(anthropicKey, forKey: "gitkanban.aiAPIKey")
        let legacy = LegacyKeySource(
            read: { defaults.string(forKey: "gitkanban.aiAPIKey") },
            remove: { defaults.removeObject(forKey: "gitkanban.aiAPIKey") })
        let store = deviceStore

        XCTAssertEqual(store.migrate(from: legacy, for: .anthropic), .moved(.thisDeviceOnly))
        XCTAssertEqual(store.key(for: .anthropic), anthropicKey)
        XCTAssertNil(defaults.string(forKey: "gitkanban.aiAPIKey"))
    }

    func testMigrationNeverOverwritesAKeyAlreadyInTheStore() throws {
        let legacyService = service + ".legacy"
        plantLegacyKeychainItem(openAIKey, service: legacyService, account: "openai")
        defer { LegacyKeySource.keychainItem(service: legacyService, account: "openai").remove() }
        let legacy = LegacyKeySource.keychainItem(service: legacyService, account: "openai")
        let store = deviceStore
        let existing = openAIKey + "-newer"
        try store.save(existing, for: .openai)

        XCTAssertEqual(store.migrate(from: legacy, for: .openai), .keptLegacy)
        XCTAssertEqual(store.key(for: .openai), existing)
        XCTAssertEqual(legacy.read(), openAIKey, "a different old key is left for the person to decide")
    }

    func testMigrationRemovesAnIdenticalDuplicate() throws {
        let legacyService = service + ".legacy"
        plantLegacyKeychainItem(openAIKey, service: legacyService, account: "openai")
        let legacy = LegacyKeySource.keychainItem(service: legacyService, account: "openai")
        let store = deviceStore
        try store.save(openAIKey, for: .openai)

        XCTAssertEqual(store.migrate(from: legacy, for: .openai), .moved(.thisDeviceOnly))
        XCTAssertNil(legacy.read())
        XCTAssertEqual(store.key(for: .openai), openAIKey)
    }

    func testMigrationKeepsAnImplausibleOldValue() {
        let suite = "gitkittie.network.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("not a key", forKey: "k")
        let legacy = LegacyKeySource(read: { defaults.string(forKey: "k") }, remove: { defaults.removeObject(forKey: "k") })

        XCTAssertEqual(deviceStore.migrate(from: legacy, for: .openai), .keptLegacy)
        XCTAssertEqual(defaults.string(forKey: "k"), "not a key")
        XCTAssertNil(deviceStore.key(for: .openai))
    }

    func testMigrationWithNothingLegacyIsANoOp() {
        let legacy = LegacyKeySource.keychainItem(service: service + ".none", account: "openai")
        XCTAssertEqual(deviceStore.migrate(from: legacy, for: .openai), .nothingToMove)
    }
}
