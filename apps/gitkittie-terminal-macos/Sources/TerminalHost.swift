import CryptoKit
import Foundation
import Security
#if os(macOS)
import LocalAuthentication
import os
#endif

struct TerminalHostAppearance: Codable, Hashable {
    var title: String?
    var color: String?
    var icon: String?
}

struct TerminalHost: Codable, Identifiable, Hashable {
    let id: UUID
    private(set) var name: String
    let url: URL
    let certificateSHA256: String?
    private(set) var appearance: TerminalHostAppearance?
    var wakeRelayURL: URL?

    var isLocal: Bool { ["localhost", "127.0.0.1"].contains(url.host ?? "") }

    func named(_ reportedName: String?) -> Self {
        var updated = self
        if let title = appearance?.title { updated.name = title }
        else if !isLocal, let reportedName, !reportedName.isEmpty { updated.name = reportedName }
        return updated
    }

    func styled(_ appearance: TerminalHostAppearance) -> Self {
        var updated = self
        updated.appearance = appearance
        return updated
    }

    init(name: String, address: String, certificateSHA256: String? = nil) throws {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, let parts = URLComponents(string: raw),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1"].contains(host)),
              let url = parts.url else { throw TerminalHostError.invalidAddress }
        id = UUID()
        self.name = label
        self.url = url
        if let certificateSHA256, parts.scheme != "https" ||
            certificateSHA256.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) == nil {
            throw TerminalHostError.invalidInvite
        }
        self.certificateSHA256 = certificateSHA256
    }

    func endpoint(_ operation: String, session: TerminalSession? = nil, columns: Int = 80, rows: Int = 24) -> URL {
        let endpoint = url.appendingPathComponent("v1").appendingPathComponent(operation)
        guard let session, var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return endpoint
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.queryItems = [
            URLQueryItem(name: "socket", value: session.socket),
            URLQueryItem(name: "id", value: session.id),
            URLQueryItem(name: "generation", value: session.generation),
            URLQueryItem(name: "columns", value: String(columns)),
            URLQueryItem(name: "rows", value: String(rows))
        ]
        return components.url ?? endpoint
    }

    func reference(to session: TerminalSession, at address: URL? = nil) -> String? {
        let endpoint = address.map { $0.appendingPathComponent("v1").appendingPathComponent("attach") } ?? self.endpoint("attach")
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = [
            URLQueryItem(name: "socket", value: session.socket),
            URLQueryItem(name: "id", value: session.id),
            URLQueryItem(name: "generation", value: session.generation)
        ]
        return parts.string
    }
}

struct TerminalSessionReference {
    let endpoint: URL
    let identity: [String]

    static func link(to reference: String) -> URL? {
        guard let target = Self(reference), target.endpoint.scheme == "https" else { return nil }
        var link = URLComponents()
        link.scheme = "gitkittie-terminal"
        link.host = "session"
        link.queryItems = [URLQueryItem(name: "ref", value: reference)]
        return link.url
    }

    init?(link: URL) {
        guard let parts = URLComponents(url: link, resolvingAgainstBaseURL: false),
              parts.scheme == "gitkittie-terminal", parts.host == "session", parts.path.isEmpty,
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 1, items[0].name == "ref",
              let reference = items[0].value else { return nil }
        self.init(reference)
        guard endpoint.scheme == "https" else { return nil }
    }

    init?(_ reference: String) {
        guard var parts = URLComponents(string: reference), parts.fragment == nil,
              parts.user == nil, parts.password == nil, parts.host != nil,
              parts.path.hasSuffix("/v1/attach"),
              let items = parts.queryItems, items.count == 3 else { return nil }
        let values = ["socket", "id", "generation"].compactMap { key in
            items.first { $0.name == key }?.value
        }
        guard values.count == 3, values.allSatisfy({ !$0.isEmpty }) else { return nil }
        parts.query = nil
        guard let endpoint = parts.url else { return nil }
        self.endpoint = endpoint
        identity = values
    }
}

struct TerminalSession: Codable, Hashable {
    let socket: String
    let id: String
    let generation: String
    let name: String
    let windows: Int
    let clients: Int
    let kind: String?
    let project: String?
    let job_id: String?
    let backend_name: String?
    let agent_state: String?
    let agent_name: String?
    let subagents_working: Int?
    let subagents_done: Int?
    let subagent_roster: [TerminalSubagent]?
    /// The host can show this session's agent conversation as Chat.
    let conversation: Bool?

    var isNativeITerm: Bool { kind == "iterm2" }
    var isLogin: Bool { kind == "login" }

    var projectID: String? { project.flatMap { $0.isEmpty ? nil : $0 } }

    var stableIdentity: [String] { [socket, id, generation] }

    var agentActivity: TerminalAgentActivity? {
        let name = agent_name.flatMap(TerminalAgentName.init(rawValue:))
        let state = agent_state.flatMap(TerminalAgentState.init(rawValue:))
        guard name != nil || state != nil else { return nil }
        return TerminalAgentActivity(name: name, state: state,
                                     subagentsWorking: subagents_working, subagentsDone: subagents_done,
                                     roster: subagent_roster ?? [])
    }
}

struct TerminalAgentActivity {
    let name: TerminalAgentName?
    let state: TerminalAgentState?
    let subagentsWorking: Int?
    let subagentsDone: Int?
    let roster: [TerminalSubagent]

    var label: String {
        [name?.label, state?.label].compactMap { $0 }.joined(separator: " · ")
    }

    var subagentCount: Int {
        max(roster.count, (subagentsWorking ?? 0) + (subagentsDone ?? 0))
    }

    var subagentsLabel: String? {
        guard subagentCount > 0 else { return nil }
        var parts = [subagentCount == 1 ? "1 subagent" : "\(subagentCount) subagents"]
        if let subagentsWorking { parts.append("\(subagentsWorking) working") }
        if let subagentsDone { parts.append("\(subagentsDone) done") }
        return parts.joined(separator: " · ")
    }
}

struct TerminalSubagent: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let state: String
    /// Newer hosts also report what the subagent is doing, which model it runs, when it started
    /// (Unix seconds) and the row it was started by. Older hosts send none of these.
    let task: String?
    let model: String?
    let started: TimeInterval?
    let parent: String?

    var statusLabel: String {
        if let activity = TerminalAgentState(rawValue: state) { return activity.label }
        switch state {
        case "queued": return "Queued"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        default: return "Unknown"
        }
    }

    var statusIcon: String {
        if let activity = TerminalAgentState(rawValue: state) { return activity.icon }
        switch state {
        case "queued": return "clock"
        case "failed": return "exclamationmark.circle"
        case "cancelled": return "xmark.circle"
        default: return "questionmark.circle"
        }
    }
}

enum TerminalAgentName: String {
    case claude, codex, gemini, opencode

    var label: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .opencode: "OpenCode"
        }
    }
}

enum TerminalAgentState: String {
    case running
    case waitingForInput = "waiting-for-input"
    case needsAttention = "needs-attention"
    case done
    case idle

    var label: String {
        switch self {
        case .running: "Working"
        case .waitingForInput: "Waiting for input"
        case .needsAttention: "Needs attention"
        case .done: "Done"
        case .idle: "Idle"
        }
    }

    var icon: String {
        switch self {
        case .running: "bolt"
        case .waitingForInput: "keyboard"
        case .needsAttention: "exclamationmark.circle"
        case .done: "checkmark.circle.fill"
        case .idle: "pause.circle"
        }
    }
}

struct SessionSelection: Codable, Hashable {
    let hostID: UUID
    let socket: String
    let sessionID: String
    let generation: String

    init(hostID: UUID, session: TerminalSession) {
        self.hostID = hostID
        socket = session.socket
        sessionID = session.id
        generation = session.generation
    }
}

struct TerminalInventory: Decodable {
    let host_name: String?
    let appearance: TerminalHostAppearance?
    let may_edit_appearance: Bool?
    let login_tools: [String]?
    let folder_browser: Bool?
    let recent_folders: [RecentSessionFolder]?
    let agents: [TerminalAgentOption]?
    let agent_instructions: TerminalAgentInstructions?
    let may_setup_agents: Bool?
    let image_uploads: Bool?
    let session_rename: Bool?
    let session_close: Bool?
    let sessions: [TerminalSession]
    let errors: [String: String]
    let projects: [TerminalProject]?
    let recoverable: [RecoverableTerminalSession]?
    let online_sources: [String]?
    let device_stats: TerminalDeviceStats?
}

struct TerminalDeviceStats: Decodable {
    let platform: String
    let uptime_seconds: Int64
    let load_one_minute: Double
    let logical_cpus: Int?
    let memory_bytes: Int64
    let memory_available_bytes: Int64
    let disk_bytes: Int64?
    let disk_available_bytes: Int64?
}

enum TerminalHostError: LocalizedError {
    case invalidAddress
    case invalidToken
    case invalidInvite
    case credentials(OSStatus)
    case untrustedCertificate
    case http(Int)
    case detail(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter a name and an HTTPS address for this host."
        case .invalidToken: "Enter the device token from the host."
        case .invalidInvite: "Paste a pairing invite issued for this host."
        case .credentials: "Couldn’t access this host’s token in Keychain."
        case .untrustedCertificate: "This device couldn’t verify the host’s HTTPS certificate."
        case .http(let code) where (300..<400).contains(code): "The host redirected the request. Use its final HTTPS address."
        case .http(401): "The host rejected this device’s token."
        case .http(let code): "The host returned HTTP \(code)."
        case .detail(let message): message
        }
    }
}

struct TerminalPairingInvite: Decodable {
    let version: Int
    let url: String
    let secret: String
    let certificate_sha256: String?
    let host_name: String?

    init(_ text: String) throws {
        guard let invite = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              invite.version == 1,
              URLComponents(string: invite.url)?.scheme == "https",
              invite.secret.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else {
            throw TerminalHostError.invalidInvite
        }
        self = invite
    }
}

enum HostCredential {
    #if os(macOS)
    private static let managed = OSAllocatedUnfairLock(initialState: [UUID: String]())
    private static let legacyKeychain = OSAllocatedUnfairLock()

    static func registerManaged(_ token: String, for id: UUID) {
        managed.withLock { $0[id] = token }
    }
    #endif

    private static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.hakobs.gitkittie.terminal.host",
            kSecAttrAccount as String: id.uuidString
        ]
    }

    static func save(_ token: String, for id: UUID) throws {
        guard token.range(of: #"^[A-Za-z0-9_-]{32,256}$"#, options: .regularExpression) != nil else {
            throw TerminalHostError.invalidToken
        }
        var attributes = query(id)
        attributes[kSecValueData as String] = Data(token.utf8)
        let status = keychainOperation { SecItemAdd(attributes as CFDictionary, nil) }
        guard status == errSecSuccess else { throw TerminalHostError.credentials(status) }
    }

    static func load(_ id: UUID, allowInteraction: Bool = false) throws -> String {
        var attributes = query(id)
        #if os(macOS)
        if let token = managed.withLock({ $0[id] }) { return token }
        if !allowInteraction {
            let authentication = LAContext()
            authentication.interactionNotAllowed = true
            attributes[kSecUseAuthenticationContext as String] = authentication
        }
        #endif
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = keychainOperation(interactive: allowInteraction) { SecItemCopyMatching(attributes as CFDictionary, &result) }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { throw TerminalHostError.credentials(status) }
        return token
    }

    static func remove(_ id: UUID) throws {
        #if os(macOS)
        if managed.withLock({ $0.removeValue(forKey: id) }) != nil { return }
        #endif
        let status = keychainOperation { SecItemDelete(query(id) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TerminalHostError.credentials(status) }
    }

    private static func keychainOperation(interactive: Bool = true, _ operation: () -> OSStatus) -> OSStatus {
        #if os(macOS)
        return legacyKeychain.withLock {
            guard !interactive else { return operation() }
            // Old pairings can live in the file-based login Keychain. It uses
            // the process interaction setting in addition to the LAContext.
            var previous = DarwinBoolean(true)
            let state = SecKeychainGetUserInteractionAllowed(&previous)
            guard state == errSecSuccess else { return state }
            let changed = SecKeychainSetUserInteractionAllowed(false)
            guard changed == errSecSuccess else { return changed }
            defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
            return operation()
        }
        #else
        return operation()
        #endif
    }
}

struct TerminalHTTP {
    private final class DirectOnly: NSObject, URLSessionTaskDelegate {
        let host: TerminalHost?

        init(host: TerminalHost? = nil) { self.host = host }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard let host, let expected = host.certificateSHA256,
                  challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            guard challenge.protectionSpace.host.caseInsensitiveCompare(host.url.host ?? "") == .orderedSame,
                  challenge.protectionSpace.port == (host.url.port ?? 443),
                  let trust = challenge.protectionSpace.serverTrust,
                  let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let pin = SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
                .map { String(format: "%02x", $0) }.joined()
            if pin == expected {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    private static let systemClient = makeClient()

    private static func makeClient(host: TerminalHost? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: DirectOnly(host: host), delegateQueue: nil)
    }

    static func client(for host: TerminalHost) -> URLSession {
        host.certificateSHA256 == nil ? systemClient : makeClient(host: host)
    }

    static func request(_ url: URL, hostID: UUID) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(try HostCredential.load(hostID))", forHTTPHeaderField: "Authorization")
        return request
    }

    static func inventory(on host: TerminalHost) async throws -> TerminalInventory {
        let request = try request(host.endpoint("sessions"), hostID: host.id)
        let (data, response) = try await load(request, on: host)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw TerminalHostError.http(code) }
        return try JSONDecoder().decode(TerminalInventory.self, from: data)
    }

    static func saveHostAppearance(_ appearance: TerminalHostAppearance, on host: TerminalHost) async throws -> TerminalHostAppearance {
        var request = try request(host.endpoint("host-appearance"), hostID: host.id)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(appearance)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await fetch(request, on: host)
    }

    static func renameSession(_ session: TerminalSession, on host: TerminalHost, name: String) async throws -> TerminalSession {
        guard var parts = URLComponents(url: host.endpoint("session-name", session: session),
                                       resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.scheme = host.url.scheme
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(["name": name])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await fetch(request, on: host)
    }

    static func closeSession(_ session: TerminalSession, on host: TerminalHost) async throws {
        struct Reply: Decodable { let closed: Bool }
        guard var parts = URLComponents(url: host.endpoint("session-close", session: session),
                                       resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.scheme = host.url.scheme
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        request.httpMethod = "POST"
        let reply: Reply = try await fetch(request, on: host)
        guard reply.closed else { throw TerminalHostError.detail("The host did not confirm that the session closed.") }
    }

    static func codexResumeCommand(on host: TerminalHost, session: TerminalSession) async throws -> String {
        struct Reply: Decodable { let id: UUID }
        guard var parts = URLComponents(url: host.endpoint("session-codex-resume", session: session),
                                       resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.scheme = host.url.scheme
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        let reply: Reply = try await fetch(request(url, hostID: host.id), on: host)
        return "codex resume \(reply.id.uuidString.lowercased())"
    }

    static func uploadImage(_ data: Data, to host: TerminalHost, session: TerminalSession) async throws -> String {
        struct Reply: Decodable { let path: String }
        guard var parts = URLComponents(url: host.endpoint("session-image", session: session),
                                       resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        parts.scheme = host.url.scheme
        guard let url = parts.url else { throw TerminalHostError.invalidAddress }
        var request = try request(url, hostID: host.id)
        request.httpMethod = "POST"
        request.httpBody = data
        request.timeoutInterval = 40
        request.setValue("image/png", forHTTPHeaderField: "Content-Type")
        let reply: Reply = try await fetch(request, on: host)
        guard reply.path.hasPrefix("/"), reply.path.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) else {
            throw TerminalHostError.detail("The host returned an invalid image path.")
        }
        return reply.path
    }

    static func redeem(_ invite: TerminalPairingInvite, on host: TerminalHost) async throws -> String {
        struct Reply: Decodable { let token: String }
        var request = URLRequest(url: host.endpoint("pair"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["secret": invite.secret])
        let reply: Reply = try await fetch(request, on: host)
        return reply.token
    }

    struct PairingRequest {
        let host: TerminalHost
        let token: String
        let receipt: String
        let verification: String
    }

    struct PairingStatus: Decodable {
        let status: String
    }

    static func requestPairing(on host: TerminalHost, device: String) async throws -> PairingRequest {
        struct Reply: Decodable { let receipt: String }
        guard let pin = host.certificateSHA256 else { throw TerminalHostError.untrustedCertificate }
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw TerminalHostError.detail("Couldn’t start a secure pairing request.")
        }
        let token = Data(random).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let verifier = pairingHash(token)
        let verification = String(pairingHash("\(pin):\(verifier)").prefix(12)).uppercased()
        var request = URLRequest(url: host.endpoint("pair-approval"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["device": device, "verifier": verifier])
        let reply: Reply = try await fetch(request, on: host)
        guard reply.receipt.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else {
            throw TerminalHostError.detail("The host returned an invalid pairing receipt.")
        }
        return PairingRequest(host: host, token: token, receipt: reply.receipt, verification: verification)
    }

    static func pairingStatus(_ pending: PairingRequest, cancel: Bool = false) async throws -> PairingStatus {
        var request = URLRequest(url: pending.host.endpoint("pair-approval").appendingPathComponent(pending.receipt))
        if cancel { request.httpMethod = "DELETE" }
        return try await fetch(request, on: pending.host)
    }

    private static func pairingHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func fetch<T: Decodable>(_ request: URLRequest, on host: TerminalHost, expectedStatus: Int = 200) async throws -> T {
        let (data, response) = try await load(request, on: host)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == expectedStatus else {
            if !(300..<400).contains(status),
               let text = String(data: data, encoding: .utf8), !text.isEmpty, text.count < 300 {
                throw TerminalHostError.detail(text)
            }
            throw TerminalHostError.http(status)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func load(_ request: URLRequest, on host: TerminalHost) async throws -> (Data, URLResponse) {
        let session = client(for: host)
        defer { if host.certificateSHA256 != nil { session.finishTasksAndInvalidate() } }
        do {
            return try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateHasBadDate, .serverCertificateNotYetValid:
                throw TerminalHostError.untrustedCertificate
            case .cancelled where host.certificateSHA256 != nil && !Task.isCancelled:
                throw TerminalHostError.untrustedCertificate
            default:
                throw error
            }
        }
    }
}
