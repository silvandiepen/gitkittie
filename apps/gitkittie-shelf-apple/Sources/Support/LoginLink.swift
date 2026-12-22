import Foundation

/// A login link pasted or scanned: `https://host/login/<secret>`. Spending it is a POST, never a GET.
struct LoginLink: Equatable, Sendable {
    let origin: URL
    let secret: String

    /// Accepts the full link, with whitespace around it. A bare secret is not accepted: the app would
    /// not know which server it belongs to.
    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "login", parts[1].hasPrefix("shelf_link_") else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = url.port
        guard let originURL = origin.url else { return nil }
        self.origin = originURL
        self.secret = parts[1]
    }
}
