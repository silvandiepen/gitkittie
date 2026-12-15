#if canImport(Security)
import Foundation
import Security

/// Stores a secret (e.g. a GitHub token) in the keychain. Generalised from
/// GitFolder's `KeychainService` so both apps share it — `service` and `account`
/// are configurable, so GitFolder and GitKanban can keep separate items.
public struct KeychainService: Sendable {
    private let service: String
    private let account: String
    /// Keychain access group. An App Group id works here, so an app and its extensions
    /// that share the group read the same item. `nil` keeps the item private to the app.
    private let accessGroup: String?

    public init(service: String, account: String = "github-token", accessGroup: String? = nil) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }

    /// Save the secret. An empty/whitespace value deletes the item instead.
    public func save(_ secret: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try delete()
            return
        }

        let data = Data(trimmed.utf8)
        let query = baseQuery()
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        if status != errSecItemNotFound {
            throw KeychainError.unhandledStatus(status)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unhandledStatus(addStatus)
        }
    }

    public func load() throws -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledStatus(status)
        }
        guard let data = result as? Data else {
            throw KeychainError.invalidData
        }
        return String(data: data, encoding: .utf8)
    }

    public func delete() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledStatus(status)
        }
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }
}

public enum KeychainError: LocalizedError, Equatable, Sendable {
    case invalidData
    case unhandledStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidData:
            return "The stored secret could not be read."
        case let .unhandledStatus(status):
            return "Keychain operation failed with status \(status)."
        }
    }
}

#else
import Foundation

/// Linux has no keychain: the secret is a file only this user can read, in
/// `$XDG_CONFIG_HOME/gitkittie/secrets` (`~/.config/...`). Same calls as the keychain version.
public struct KeychainService: Sendable {
    private let service: String
    private let account: String

    public init(service: String, account: String = "github-token", accessGroup: String? = nil) {
        self.service = service
        self.account = account
    }

    static var directory: URL {
        let environment = ProcessInfo.processInfo.environment
        let base = environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config", isDirectory: true)
        return base.appendingPathComponent("gitkittie/secrets", isDirectory: true)
    }

    private var file: URL {
        let name = "\(service)|\(account)".map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? String($0) : "_" }.joined()
        return Self.directory.appendingPathComponent(name)
    }

    public func save(_ secret: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: Self.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(secret.utf8).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public func load() throws -> String? {
        guard let data = FileManager.default.contents(atPath: file.path) else { return nil }
        guard let secret = String(data: data, encoding: .utf8) else { throw KeychainError.invalidData }
        return secret
    }

    public func delete() throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }
}

public enum KeychainError: LocalizedError, Equatable, Sendable {
    case invalidData
    case unhandledStatus(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidData: return "The stored secret could not be read."
        case let .unhandledStatus(status): return "Storing the secret failed (\(status))."
        }
    }
}
#endif
