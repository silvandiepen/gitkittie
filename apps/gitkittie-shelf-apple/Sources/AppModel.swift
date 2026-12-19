import Foundation
import Observation

/// The one UI-facing state object. Views read it and call its methods; services stay UI-agnostic.
@MainActor
@Observable
final class AppModel {
    static let defaultServer = URL(string: "https://shelf.hakobs.com")!
    private static let serverKey = "serverURL"

    enum Section: Hashable { case signIn, builds, devices, tokens, settings }

    // MARK: State

    private(set) var serverURL: URL
    private(set) var session: ShelfSession?
    private(set) var apps: [ShelfAppEntry] = []
    private(set) var buildsByKey: [String: [ShelfBuild]] = [:]
    private(set) var devices: [ShelfDevice] = []
    private(set) var tokens: [ShelfToken] = []
    private(set) var retention: [RetentionSetting] = []
    private(set) var defaultKeep = 10
    private(set) var loading: Set<Section> = []
    /// One inline error per section; cleared by the next successful load of that section.
    private(set) var errors: [Section: String] = [:]

    let viewer = ViewerPlatform.current
    private let store = TokenStore()
    private var token: String?
    private let defaults: UserDefaults

    var isSignedIn: Bool { session != nil }
    var canManage: Bool { session?.manage == true }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        serverURL = defaults.string(forKey: Self.serverKey).flatMap(URL.init(string:)) ?? Self.defaultServer
        do {
            token = try store.read()
        } catch {
            errors[.signIn] = "The Keychain could not be read: \(error.localizedDescription)"
        }
    }

    private var client: ShelfClient? {
        token.map { ShelfClient(baseURL: serverURL, token: $0) }
    }

    // MARK: Launch and sign-in

    /// Called once at launch: ask the server who the stored token is.
    func restore() async {
        guard let client else { return }
        do {
            let me = try await client.me()
            session = ShelfSession(id: me.id, name: me.name, manage: me.manage, platform: me.platform)
            errors[.signIn] = nil
            await refreshBuilds()
        } catch let error as ShelfError where error.isUnauthorized {
            discardToken()
            errors[.signIn] = error.message
        } catch {
            // Offline at launch: keep the token, show the problem, let the person retry.
            errors[.signIn] = error.localizedDescription
        }
    }

    /// Spend a pasted or scanned login link. The link names the server, which becomes the server URL.
    func signIn(with text: String) async {
        guard let link = LoginLink(text) else {
            errors[.signIn] = "That is not a Shelf login link. It looks like https://shelf.hakobs.com/login/shelf_link_…"
            return
        }
        loading.insert(.signIn)
        defer { loading.remove(.signIn) }
        do {
            let result = try await ShelfClient.signIn(link: link, platform: viewer)
            try store.save(result.token)
            token = result.token
            setServer(link.origin)
            session = ShelfSession(id: result.id, name: result.name, manage: result.manage, platform: result.platform)
            errors[.signIn] = nil
            await refreshBuilds()
        } catch {
            errors[.signIn] = error.localizedDescription
        }
    }

    /// Revoke this device's token on the server, then delete it here. If the server cannot be reached
    /// the token stays, so the person can try again rather than leave a live token nobody holds.
    func signOut() async {
        guard let client else { return }
        do {
            try await client.signOut()
        } catch let error as ShelfError where !error.isUnauthorized {
            errors[.settings] = "Could not sign out: \(error.message)"
            return
        } catch {}
        discardToken()
    }

    /// A token belongs to one server, so a different server means a different sign-in.
    func changeServer(to text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil else {
            errors[.settings] = "That is not a server address. Use https://… ."
            return false
        }
        errors[.settings] = nil
        guard url != serverURL else { return true }
        setServer(url)
        discardToken()
        return true
    }

    private func setServer(_ url: URL) {
        serverURL = url
        defaults.set(url.absoluteString, forKey: Self.serverKey)
    }

    private func discardToken() {
        do { try store.delete() } catch { errors[.signIn] = "The Keychain could not be cleared: \(error.localizedDescription)" }
        token = nil
        session = nil
        apps = []
        buildsByKey = [:]
        devices = []
        tokens = []
        retention = []
    }

    // MARK: Loading

    private func run(_ section: Section, _ work: (ShelfClient) async throws -> Void) async {
        guard let client else { return }
        loading.insert(section)
        defer { loading.remove(section) }
        do {
            try await work(client)
            errors[section] = nil
        } catch let error as ShelfError where error.isUnauthorized {
            discardToken()
            errors[.signIn] = error.message
        } catch {
            errors[section] = error.localizedDescription
        }
    }

    func refreshBuilds() async {
        await run(.builds) { client in
            apps = try await client.apps()
            buildsByKey = [:]
        }
    }

    func loadBuilds(app: String, channel: String) async {
        await run(.builds) { client in
            buildsByKey["\(app)/\(channel)"] = try await client.builds(app: app, channel: channel)
        }
    }

    func builds(app: String, channel: String) -> [ShelfBuild] { buildsByKey["\(app)/\(channel)"] ?? [] }

    func refreshDevices() async {
        guard canManage else { return }
        await run(.devices) { client in devices = try await client.devices() }
    }

    func refreshTokens() async {
        guard canManage else { return }
        await run(.tokens) { client in tokens = try await client.tokens().filter { $0.kind == "push" && $0.revokedAt == nil } }
    }

    func refreshSettings() async {
        guard canManage else { return }
        await run(.settings) { client in
            let settings = try await client.settings()
            defaultKeep = settings.defaultKeep
            retention = settings.retention
        }
    }

    // MARK: Managing

    func invite(name: String, lifetime: InviteLifetime, manage: Bool) async -> InviteResponse? {
        var created: InviteResponse?
        await run(.devices) { client in created = try await client.invite(name: name, lifetime: lifetime, manage: manage) }
        return created
    }

    func revokeDevice(_ device: ShelfDevice) async {
        await run(.devices) { client in
            try await client.revoke(tokenID: device.id)
            devices = try await client.devices()
        }
    }

    func createPushToken(name: String) async -> NewPushToken? {
        var created: NewPushToken?
        await run(.tokens) { client in
            created = try await client.createPushToken(name: name)
            tokens = try await client.tokens().filter { $0.kind == "push" && $0.revokedAt == nil }
        }
        return created
    }

    func revokeToken(_ token: ShelfToken) async {
        await run(.tokens) { client in
            try await client.revoke(tokenID: token.id)
            tokens = try await client.tokens().filter { $0.kind == "push" && $0.revokedAt == nil }
        }
    }

    func setRetention(app: String, channel: String, keep: Int?) async {
        await run(.settings) { client in retention = try await client.setRetention(app: app, channel: channel, keep: keep) }
    }
}
