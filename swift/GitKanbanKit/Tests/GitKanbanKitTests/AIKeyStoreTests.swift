import XCTest
import GitKittieKit
import GitKittieNetworkKeys
@testable import GitKanbanKit

/// Tasks keeps its AI key in the shared GitKittie key store. These run against a real keychain item under a unique
/// service, with no access group (the test runner is unsigned), so they cover the Tasks side: the move out of
/// UserDefaults, the per-provider key and what the settings say.
@MainActor
final class AIKeyStoreTests: XCTestCase {
    private var suite = ""
    private var service = ""
    private let anthropicKey = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"
    private let openAIKey = "sk-proj-abcdefghijklmnopqrstuvwxyz0123456789"

    override func setUp() {
        suite = "gitkanban.tests.aikey." + UUID().uuidString
        service = "app.hakobs.gitkittie.network.tests." + UUID().uuidString
    }

    override func tearDown() {
        let store = deviceStore
        for provider in NetworkKeyProvider.allCases { try? store.remove(for: provider) }
        AppModel.removeTestStorage(suite)
    }

    private var deviceStore: NetworkKeyStore {
        NetworkKeyStore(service: service, accessGroup: nil, usesDataProtectionKeychain: false)
    }

    private func model() -> AppModel {
        let model = AppModel.testing(suite: suite, keychainService: suite)
        model.networkKeys = TasksNetworkKeys(store: deviceStore)
        return model
    }

    func testProvidersMapToKeySlots() {
        let keys = TasksNetworkKeys(store: deviceStore)
        XCTAssertEqual(keys.provider(for: .openAICompatible), .openai)
        XCTAssertEqual(keys.provider(for: .anthropic), .anthropic)
        XCTAssertEqual(keys.provider(for: .gemini), .gemini)
        XCTAssertNil(keys.provider(for: .onDevice))
        XCTAssertEqual(keys.reachNote(for: .onDevice), "This device only")
    }

    func testKeyInDefaultsMovesToTheStoreAndIsDeleted() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("anthropic", forKey: "gitkanban.aiProvider")
        defaults.set(anthropicKey, forKey: "gitkanban.aiAPIKey")

        let app = model()
        await app.restoreForSharing()

        XCTAssertEqual(app.aiAPIKey, anthropicKey)
        XCTAssertEqual(deviceStore.key(for: .anthropic), anthropicKey)
        XCTAssertNil(defaults.string(forKey: "gitkanban.aiAPIKey"), "the plaintext copy is gone")
        XCTAssertEqual(app.aiKeyNote, "This device only", "an unsigned run has no shared group")
    }

    func testSavingStoresTheKeyPerProviderAndNeverInDefaults() async throws {
        let app = model()
        await app.restoreForSharing()
        app.aiProvider = .anthropic
        app.aiAPIKey = "  \(anthropicKey) "
        app.saveAIConfig()
        XCTAssertNil(app.aiKeyIssue)
        XCTAssertEqual(deviceStore.key(for: .anthropic), anthropicKey)
        XCTAssertNil(UserDefaults(suiteName: suite)?.string(forKey: "gitkanban.aiAPIKey"))

        // Another provider has its own key; switching shows it, switching back shows the first.
        app.aiProvider = .openAICompatible
        XCTAssertEqual(app.aiAPIKey, "")
        app.aiAPIKey = openAIKey
        app.saveAIConfig()
        XCTAssertEqual(deviceStore.key(for: .openai), openAIKey)
        app.aiProvider = .anthropic
        XCTAssertEqual(app.aiAPIKey, anthropicKey)
    }

    func testImplausibleKeyIsReportedAndNotSaved() async {
        let app = model()
        await app.restoreForSharing()
        app.aiProvider = .anthropic
        app.aiAPIKey = "not a key"
        app.saveAIConfig()
        XCTAssertNotNil(app.aiKeyIssue)
        XCTAssertNil(deviceStore.key(for: .anthropic))
    }

    func testEmptyingTheFieldRemovesTheKey() async throws {
        try deviceStore.save(anthropicKey, for: .anthropic)
        let app = model()
        UserDefaults(suiteName: suite)?.set("anthropic", forKey: "gitkanban.aiProvider")
        await app.restoreForSharing()
        XCTAssertEqual(app.aiAPIKey, anthropicKey)
        app.aiAPIKey = ""
        app.saveAIConfig()
        XCTAssertNil(deviceStore.key(for: .anthropic))
    }
}
