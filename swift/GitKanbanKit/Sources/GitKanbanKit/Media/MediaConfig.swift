import Foundation

// The media store's repo-side files. A repo that keeps its pictures and big attachments in the
// GitKittie media service carries `.gitkanban/media.json` (where, which space, the key) and
// stores a small *pointer* file in place of each stored file. The TypeScript twin is in
// `packages/gitkanban-core`; both are tested against `tests/fixtures/media-pointer-vectors.json`.

/// `.gitkanban/media.json`: which media service, which space, and the key that opens it.
/// Whoever can read the repo can read the key, the same trade as `relay.json`.
public struct MediaConfig: Equatable, Sendable {
    /// Where the file lives, relative to the repo root.
    public static let path = ".gitkanban/media.json"

    /// The service's base URL, e.g. `https://gitkittie-media.vandipyan.workers.dev`.
    public var url: String
    /// 32 lowercase hex characters.
    public var space: String
    /// 64 lowercase hex characters; sent as the bearer token. Never log it.
    public var key: String

    public init(url: String, space: String, key: String) {
        self.url = url
        self.space = space
        self.key = key
    }

    /// Why a `media.json` was refused.
    public struct ParseError: Error, Equatable, Sendable, LocalizedError {
        public let reason: String
        public var errorDescription: String? { "media.json is not valid: \(reason)" }
    }

    /// Reads `media.json` bytes. Throws `ParseError` for anything not exactly version 1 with a
    /// usable URL, a 32-hex space and a 64-hex key.
    public static func parse(_ data: Data) throws -> MediaConfig {
        struct Raw: Decodable { let version: Int?; let url: String?; let space: String?; let key: String? }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else {
            throw ParseError(reason: "not a JSON object")
        }
        guard raw.version == 1 else { throw ParseError(reason: "unsupported version") }
        guard let url = raw.url, let parsed = URL(string: url), let host = parsed.host, !host.isEmpty,
              parsed.scheme == "https" || (parsed.scheme == "http" && (host == "localhost" || host == "127.0.0.1"))
        else { throw ParseError(reason: "url must be an https address") }
        guard let space = raw.space, MediaHex.isLowerHex(space, length: 32) else {
            throw ParseError(reason: "space must be 32 lowercase hex characters")
        }
        guard let key = raw.key, MediaHex.isLowerHex(key, length: 64) else {
            throw ParseError(reason: "key must be 64 lowercase hex characters")
        }
        return MediaConfig(url: url, space: space, key: key)
    }

    /// The bytes to commit: pretty JSON in the fixed order version, url, space, key.
    public func serialised() -> Data {
        func quoted(_ text: String) -> String {
            guard let data = try? JSONEncoder().encode(text), let out = String(data: data, encoding: .utf8) else {
                return "\"\""
            }
            return out
        }
        let text = "{\n  \"version\": 1,\n  \"url\": \(quoted(url)),\n  \"space\": \(quoted(space)),\n  \"key\": \(quoted(key))\n}\n"
        return Data(text.utf8)
    }
}

enum MediaHex {
    static func isLowerHex(_ text: String, length: Int) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func string(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// The small file a repo holds instead of a stored file's bytes.
///
/// ```
/// gitkittie-media 1
/// sha256 <64 lowercase hex>
/// size <decimal>
/// type <mime>
/// name <optional>
/// ```
///
/// A file is a pointer only when it is at most 512 bytes, starts with `gitkittie-media 1\n` and
/// parses completely: fixed order, no extra or blank lines, canonical decimal size, no CR or NUL,
/// lowercase hex. Anything else is ordinary content and `parse` returns nil.
public struct MediaPointer: Equatable, Sendable {
    public static let maxBytes = 512
    static let magic = Array("gitkittie-media 1\n".utf8)
    /// Sizes above this are not representable in the TypeScript twin (`Number.MAX_SAFE_INTEGER`).
    static let maxSize = (1 << 53) - 1

    public var sha256: String
    public var size: Int
    public var type: String
    public var name: String?

    public init(sha256: String, size: Int, type: String, name: String? = nil) {
        self.sha256 = sha256
        self.size = size
        self.type = type
        self.name = name
    }

    /// The pointer a file's bytes are, or nil when they are ordinary content.
    public static func parse(_ data: Data) -> MediaPointer? {
        guard data.count <= maxBytes, data.starts(with: magic) else { return nil }
        let bytes = [UInt8](data)
        var lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map { Array($0) }
        guard lines.last?.isEmpty == true else { return nil } // needs the trailing newline
        lines.removeLast()
        guard lines.count == 4 || lines.count == 5, lines[0] == Array("gitkittie-media 1".utf8) else { return nil }
        guard !bytes.contains(0x0D), !bytes.contains(0x00) else { return nil }

        func value(_ line: [UInt8], key: String) -> [UInt8]? {
            let prefix = Array((key + " ").utf8)
            guard line.starts(with: prefix) else { return nil }
            return Array(line.dropFirst(prefix.count))
        }
        guard let hash = value(lines[1], key: "sha256"), hash.count == 64,
              hash.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }),
              let digits = value(lines[2], key: "size"), !digits.isEmpty, digits.count <= 16,
              digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), digits[0] != 0x30 || digits.count == 1,
              let size = Int(String(decoding: digits, as: UTF8.self)), size <= maxSize,
              let typeBytes = value(lines[3], key: "type"), !typeBytes.isEmpty,
              typeBytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F })
        else { return nil }
        let type = String(decoding: typeBytes, as: UTF8.self)
        let parts = type.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }

        var name: String?
        if lines.count == 5 {
            guard let nameBytes = value(lines[4], key: "name"), !nameBytes.isEmpty,
                  let text = String(data: Data(nameBytes), encoding: .utf8),
                  text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
            else { return nil }
            name = text
        }
        return MediaPointer(sha256: String(decoding: hash, as: UTF8.self), size: size, type: type, name: name)
    }

    /// The bytes to commit. Leaves the name out when it is empty, holds a control character, or
    /// would push the file past 512 bytes.
    public func serialised() -> Data {
        let head = "gitkittie-media 1\nsha256 \(sha256)\nsize \(size)\ntype \(type)\n"
        if let name, !name.isEmpty, name.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
            let full = Data((head + "name \(name)\n").utf8)
            if full.count <= Self.maxBytes { return full }
        }
        return Data(head.utf8)
    }
}
