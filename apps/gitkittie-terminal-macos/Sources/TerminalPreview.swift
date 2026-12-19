import Foundation
import Observation
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Preview of a session's dev server through the host connection.
//
// The page loads from `gkpreview://<origin>/path`, an origin of its own, so absolute paths (`/assets/app.js`) stay inside
// the preview. A WKURLSchemeHandler maps every request to the host's authenticated
// `/v1/preview/<session>/<port>/path` route and adds the credential; the page never sees it and the dev server never gets it.
// WebSockets do not go through scheme handlers, so a small script replaces `WebSocket` for the page and relays its sockets
// through the same route (Vite and webpack hot reload keep working).

/// A local web server the host found in a session.
struct TerminalPreview: Codable, Hashable, Identifiable {
    let port: Int
    let scheme: String?
    let url_hint: String?
    let title: String?
    /// Listening on a wildcard address, so other machines can reach it directly.
    let exposed: Bool?
    /// Its address was printed in the session's output.
    let seen: Bool?

    var id: Int { port }
    var label: String { "localhost:\(port)" }

    /// The path (and query) the server printed, or "/".
    var startPath: String {
        guard let hint = url_hint, let parts = URLComponents(string: hint) else { return "/" }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        return parts.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
    }
}

enum TerminalPreviewAddress {
    static let scheme = "gkpreview"
    static let loopbackNames: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0", "[::]"]

    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return loopbackNames.contains(host) || host.hasPrefix("127.")
    }

    /// The page's own origin: one per host and port, so each dev server keeps its own storage.
    static func origin(host: TerminalHost, port: Int) -> String {
        "h" + host.id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") + "p\(port)"
    }

    static func pageURL(origin: String, pathAndQuery: String) -> URL? {
        URL(string: "\(scheme)://\(origin)\(pathAndQuery.hasPrefix("/") ? pathAndQuery : "/" + pathAndQuery)")
    }

    /// `localhost:5173/path?q`, what the address bar shows for a page URL.
    static func display(_ url: URL?, port: Int) -> String {
        guard let url, url.scheme == scheme else { return "localhost:\(port)" }
        let path = url.path(percentEncoded: false)
        return "localhost:\(port)" + (path.isEmpty ? "/" : path) + (url.query(percentEncoded: false).map { "?\($0)" } ?? "")
    }

    static func sessionKey(_ session: TerminalSession) -> String {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        return [session.socket, session.id, session.generation]
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }.joined(separator: "~")
    }

    /// The host's proxy route for a path on the dev server (`path` is percent-encoded, `query` too).
    static func routePath(session: TerminalSession, port: Int, path: String, query: String?) -> String {
        "/v1/preview/\(sessionKey(session))/\(port)" + (path.hasPrefix("/") ? path : "/" + path) + (query.map { "?\($0)" } ?? "")
    }

    static func hostURL(_ host: TerminalHost, route: String, websocket: Bool = false) -> URL? {
        var base = host.url.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        var text = base + route
        if websocket { text = text.replacingOccurrences(of: "https://", with: "wss://", options: .anchored)
            .replacingOccurrences(of: "http://", with: "ws://", options: .anchored) }
        return URL(string: text)
    }

    /// An address another app can open without the host connection: only when the host is this Mac, or the server listens
    /// on every address and the host is reached over a tailnet. Otherwise nil, and Open in Browser is not offered.
    static func directURL(host: TerminalHost, preview: TerminalPreview, path: String) -> URL? {
        guard let name = host.url.host?.lowercased() else { return nil }
        let scheme = preview.scheme ?? "http"
        if host.isLocal {
            #if os(macOS)
            return URL(string: "\(scheme)://localhost:\(preview.port)\(path)")
            #else
            return nil
            #endif
        }
        guard preview.exposed == true, name.hasSuffix(".ts.net") || isTailnetAddress(name) else { return nil }
        return URL(string: "\(scheme)://\(name.contains(":") ? "[\(name)]" : name):\(preview.port)\(path)")
    }

    private static func isTailnetAddress(_ name: String) -> Bool {
        let parts = name.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
}

/// The address bar, history buttons and loading state, fed by the web view.
@MainActor @Observable final class TerminalPreviewModel {
    var address = ""
    var title = ""
    var canGoBack = false
    var canGoForward = false
    var loading = false
    var failure: String?
    var currentPath = "/"
    @ObservationIgnored weak var webView: WKWebView?

    func back() { webView?.goBack() }
    func forward() { webView?.goForward() }
    func reload() { failure = nil; webView?.reloadFromOrigin() }
    func stop() { webView?.stopLoading() }
}

/// Maps the page's requests and sockets to the host. Lives as long as one preview pane.
@MainActor
final class TerminalPreviewBridge: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
    private final class Delegate: TerminalHTTP.DirectOnly, URLSessionDataDelegate, URLSessionWebSocketDelegate {
        weak var bridge: TerminalPreviewBridge?

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            completionHandler(.allow)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.bridge?.received(response, from: dataTask) } }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.bridge?.received(data, from: dataTask) } }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.bridge?.finished(task, error: error) } }
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.bridge?.socketOpened(webSocketTask, protocol: `protocol` ?? "") } }
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.bridge?.socketClosed(webSocketTask, code: closeCode.rawValue, reason: reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
                }
            }
        }
    }

    private final class Pending {
        let task: WKURLSchemeTask
        var url: URL
        var method: String
        var body: Data?
        let headers: [String: String]
        var dataTask: URLSessionDataTask?
        var redirects = 0
        var responded = false

        init(task: WKURLSchemeTask, url: URL, method: String, body: Data?, headers: [String: String]) {
            self.task = task
            self.url = url
            self.method = method
            self.body = body
            self.headers = headers
        }
    }

    let host: TerminalHost
    let session: TerminalSession
    let port: Int
    let origin: String
    weak var webView: WKWebView?
    private let delegate: Delegate
    private let urlSession: URLSession
    private var active: [ObjectIdentifier: Pending] = [:]
    private var requests: [Int: Pending] = [:]
    private var sockets: [Int: URLSessionWebSocketTask] = [:]
    private var socketIDs: [Int: Int] = [:]
    static let socketHandler = "gkws"
    private static let maxBody = 64 * 1024 * 1024
    // Headers the page's own context sets that must not reach the host or the dev server as they are.
    private static let dropped: Set<String> = ["host", "origin", "referer", "authorization", "cookie", "accept-encoding",
                                               "content-length", "connection", "upgrade", "sec-fetch-site", "sec-fetch-mode",
                                               "sec-fetch-dest", "sec-fetch-user"]

    init(host: TerminalHost, session: TerminalSession, port: Int) {
        self.host = host
        self.session = session
        self.port = port
        origin = TerminalPreviewAddress.origin(host: host, port: port)
        delegate = Delegate(host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        urlSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        super.init()
        delegate.bridge = self
    }

    func shutdown() {
        closeSockets()
        for pending in active.values { pending.dataTask?.cancel() }
        active.removeAll()
        requests.removeAll()
        urlSession.invalidateAndCancel()
    }

    // MARK: Requests

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard let url = request.url, url.scheme == TerminalPreviewAddress.scheme, url.host() == origin else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] where !Self.dropped.contains(name.lowercased()) {
            headers[name] = value
        }
        let pending = Pending(task: urlSchemeTask, url: url, method: request.httpMethod ?? "GET",
                              body: Self.body(of: request), headers: headers)
        active[ObjectIdentifier(urlSchemeTask)] = pending
        send(pending)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        guard let pending = active.removeValue(forKey: ObjectIdentifier(urlSchemeTask)) else { return }
        if let task = pending.dataTask {
            requests.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
    }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable, data.count <= maxBody {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func send(_ pending: Pending) {
        let url = pending.url
        let route = TerminalPreviewAddress.routePath(session: session, port: port,
                                                     path: url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true),
                                                     query: url.query(percentEncoded: true))
        do {
            guard let target = TerminalPreviewAddress.hostURL(host, route: route) else { throw TerminalHostError.invalidAddress }
            var request = try TerminalHTTP.request(target, hostID: host.id)
            request.httpMethod = pending.method
            for (name, value) in pending.headers { request.setValue(value, forHTTPHeaderField: name) }
            // The host passes bytes through untouched, so ask for them uncompressed.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.httpBody = pending.body
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let task = urlSession.dataTask(with: request)
            pending.dataTask = task
            requests[task.taskIdentifier] = pending
            task.resume()
        } catch {
            fail(pending, error)
        }
    }

    private func isMainDocument(_ pending: Pending) -> Bool {
        let request = pending.task.request
        return request.mainDocumentURL == request.url || request.value(forHTTPHeaderField: "Sec-Fetch-Dest") == "document"
    }

    fileprivate func received(_ response: URLResponse, from task: URLSessionDataTask) {
        guard let pending = requests[task.taskIdentifier], let http = response as? HTTPURLResponse else { return }
        if (301...308).contains(http.statusCode), http.statusCode != 304, http.statusCode != 305, http.statusCode != 306,
           let location = http.value(forHTTPHeaderField: "Location") {
            redirect(pending, to: location, status: http.statusCode)
            return
        }
        var fields: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            guard let name = key as? String, let text = value as? String else { continue }
            // Cookies cannot be kept on a custom scheme; the rest is hop-by-hop or describes the host's connection.
            if ["set-cookie", "transfer-encoding", "connection", "keep-alive", "content-length"].contains(name.lowercased()) { continue }
            fields[name] = text
        }
        guard let url = pending.task.request.url,
              let answer = HTTPURLResponse(url: url, statusCode: http.statusCode, httpVersion: "HTTP/1.1", headerFields: fields) else {
            fail(pending, URLError(.badServerResponse))
            return
        }
        pending.responded = true
        pending.task.didReceive(answer)
    }

    private func redirect(_ pending: Pending, to location: String, status: Int) {
        if let task = pending.dataTask {
            requests.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        guard let target = URL(string: location, relativeTo: pending.url)?.absoluteURL else {
            fail(pending, URLError(.badServerResponse))
            return
        }
        let inside = target.scheme == TerminalPreviewAddress.scheme && target.host() == origin
        if isMainDocument(pending) {
            // A page navigation that redirects becomes a new navigation, so the address and history stay right.
            active.removeValue(forKey: ObjectIdentifier(pending.task))
            pending.task.didFailWithError(URLError(.cancelled))
            webView?.load(URLRequest(url: target))
            return
        }
        guard inside, pending.redirects < 10 else {
            fail(pending, URLError(.httpTooManyRedirects))
            return
        }
        // A subresource follows within the preview; 301/302/303 turn a write into a read, as browsers do.
        pending.redirects += 1
        pending.url = target
        if [301, 302, 303].contains(status), pending.method != "GET", pending.method != "HEAD" {
            pending.method = "GET"
            pending.body = nil
        }
        send(pending)
    }

    fileprivate func received(_ data: Data, from task: URLSessionDataTask) {
        guard let pending = requests[task.taskIdentifier], pending.responded else { return }
        pending.task.didReceive(data)
    }

    fileprivate func finished(_ task: URLSessionTask, error: Error?) {
        if let socket = task as? URLSessionWebSocketTask {
            if let id = socketIDs[socket.taskIdentifier], error != nil { socketFailed(id) }
            return
        }
        guard let pending = requests.removeValue(forKey: task.taskIdentifier) else { return }
        if let error {
            if (error as? URLError)?.code == .cancelled { return }
            fail(pending, error)
        } else {
            active.removeValue(forKey: ObjectIdentifier(pending.task))
            pending.task.didFinish()
        }
    }

    private func fail(_ pending: Pending, _ error: Error) {
        guard active.removeValue(forKey: ObjectIdentifier(pending.task)) != nil else { return }
        if let task = pending.dataTask { requests.removeValue(forKey: task.taskIdentifier) }
        pending.task.didFailWithError(error)
    }

    // MARK: WebSockets

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.socketHandler, let body = message.body as? [String: Any],
              let op = body["op"] as? String, let id = body["id"] as? Int else { return }
        switch op {
        case "open": openSocket(id, address: body["url"] as? String ?? "", protocols: body["protocols"] as? [String] ?? [])
        case "send":
            guard let task = sockets[id] else { return }
            if let text = body["text"] as? String {
                task.send(.string(text)) { _ in }
            } else if let encoded = body["base64"] as? String, let data = Data(base64Encoded: encoded) {
                task.send(.data(data)) { _ in }
            }
        case "close":
            guard let task = sockets[id] else { return }
            let code = URLSessionWebSocketTask.CloseCode(rawValue: body["code"] as? Int ?? 1000) ?? .normalClosure
            task.cancel(with: code, reason: (body["reason"] as? String)?.data(using: .utf8))
        default: break
        }
    }

    private func openSocket(_ id: Int, address: String, protocols: [String]) {
        // Only the preview's own origin or a localhost address maps to the dev server; anything else is refused.
        guard let url = URL(string: address), TerminalPreviewAddress.isLoopback(url.host()) || url.host() == origin else {
            emit(id, ["type": "error"]); emit(id, ["type": "close", "code": 1006, "reason": "", "clean": false])
            return
        }
        let target = url.host() == origin ? port : (url.port ?? port)
        let route = TerminalPreviewAddress.routePath(session: session, port: target,
                                                     path: url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true),
                                                     query: url.query(percentEncoded: true))
        do {
            guard let hostURL = TerminalPreviewAddress.hostURL(host, route: route, websocket: true) else {
                throw TerminalHostError.invalidAddress
            }
            var request = try TerminalHTTP.request(hostURL, hostID: host.id)
            if !protocols.isEmpty { request.setValue(protocols.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol") }
            let task = urlSession.webSocketTask(with: request)
            task.maximumMessageSize = 16 * 1024 * 1024
            sockets[id] = task
            socketIDs[task.taskIdentifier] = id
            task.resume()
            receive(id, from: task)
        } catch {
            socketFailed(id)
        }
    }

    private func receive(_ id: Int, from task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.sockets[id] === task else { return }
                    switch result {
                    case .success(.string(let text)):
                        self.emit(id, ["type": "message", "text": text])
                        self.receive(id, from: task)
                    case .success(.data(let data)):
                        self.emit(id, ["type": "message", "base64": data.base64EncodedString()])
                        self.receive(id, from: task)
                    case .success: self.receive(id, from: task)
                    case .failure: self.socketFailed(id)
                    }
                }
            }
        }
    }

    fileprivate func socketOpened(_ task: URLSessionWebSocketTask, protocol name: String) {
        guard let id = socketIDs[task.taskIdentifier] else { return }
        emit(id, ["type": "open", "protocol": name])
    }

    fileprivate func socketClosed(_ task: URLSessionWebSocketTask, code: Int, reason: String) {
        guard let id = socketIDs[task.taskIdentifier], sockets[id] === task else { return }
        forget(id)
        emit(id, ["type": "close", "code": code, "reason": reason, "clean": true])
    }

    private func socketFailed(_ id: Int) {
        guard sockets[id] != nil else { return }
        forget(id)
        emit(id, ["type": "error"])
        emit(id, ["type": "close", "code": 1006, "reason": "", "clean": false])
    }

    private func forget(_ id: Int) {
        if let task = sockets.removeValue(forKey: id) {
            socketIDs.removeValue(forKey: task.taskIdentifier)
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    /// The page navigated away: its sockets go with it.
    func closeSockets() {
        for id in Array(sockets.keys) { forget(id) }
    }

    private func emit(_ id: Int, _ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let json = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.__gkWebSocketEvent&&window.__gkWebSocketEvent(\(id),\(json))", completionHandler: nil)
    }

    /// Replaces `WebSocket` in the page with one relayed through the host.
    static let socketScript = """
    (() => {
      if (window.__gkWebSocketEvent) return;
      const Native = window.WebSocket;
      const sockets = new Map();
      let next = 1;
      const post = message => window.webkit.messageHandlers.\(socketHandler).postMessage(message);
      const local = new Set(['localhost', '127.0.0.1', '[::1]', '::1', '0.0.0.0', location.hostname]);
      const encode = bytes => { let text = ''; for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000)); return btoa(text); };
      const decode = text => { const raw = atob(text); const bytes = new Uint8Array(raw.length); for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i); return bytes; };
      class GKWebSocket extends EventTarget {
        constructor(url, protocols) {
          super();
          const parsed = new URL(String(url), location.href);
          if (parsed.protocol === 'http:' || parsed.protocol === '\(TerminalPreviewAddress.scheme):') parsed.protocol = 'ws:';
          else if (parsed.protocol === 'https:') parsed.protocol = 'wss:';
          if (parsed.protocol !== 'ws:' && parsed.protocol !== 'wss:') throw new DOMException('The URL must use ws: or wss:', 'SyntaxError');
          if (!local.has(parsed.hostname)) return new Native(url, protocols);
          const list = protocols === undefined ? [] : (Array.isArray(protocols) ? protocols : [protocols]).map(String);
          this._id = next++; this._ready = 0; this._url = parsed.href; this._protocol = ''; this._type = 'blob';
          this.onopen = this.onmessage = this.onerror = this.onclose = null;
          sockets.set(this._id, this);
          post({ op: 'open', id: this._id, url: parsed.href, protocols: list });
        }
        get url() { return this._url; }
        get readyState() { return this._ready; }
        get bufferedAmount() { return 0; }
        get extensions() { return ''; }
        get protocol() { return this._protocol; }
        get binaryType() { return this._type; }
        set binaryType(value) { if (value === 'blob' || value === 'arraybuffer') this._type = value; }
        send(data) {
          if (this._ready === 0) throw new DOMException('The socket is still connecting', 'InvalidStateError');
          if (this._ready !== 1) return;
          if (typeof data === 'string') post({ op: 'send', id: this._id, text: data });
          else if (data instanceof ArrayBuffer) post({ op: 'send', id: this._id, base64: encode(new Uint8Array(data)) });
          else if (ArrayBuffer.isView(data)) post({ op: 'send', id: this._id, base64: encode(new Uint8Array(data.buffer, data.byteOffset, data.byteLength)) });
          else if (data instanceof Blob) data.arrayBuffer().then(buffer => this._ready === 1 && post({ op: 'send', id: this._id, base64: encode(new Uint8Array(buffer)) }));
          else post({ op: 'send', id: this._id, text: String(data) });
        }
        close(code, reason) {
          if (this._ready >= 2) return;
          this._ready = 2;
          post({ op: 'close', id: this._id, code: code === undefined ? 1000 : code, reason: reason === undefined ? '' : String(reason) });
        }
        _event(event) {
          let made;
          if (event.type === 'open') { this._ready = 1; this._protocol = event.protocol || ''; made = new Event('open'); }
          else if (event.type === 'message') {
            let data = event.text;
            if (data === undefined) { const bytes = decode(event.base64); data = this._type === 'arraybuffer' ? bytes.buffer : new Blob([bytes]); }
            made = new MessageEvent('message', { data });
          } else if (event.type === 'error') made = new Event('error');
          else if (event.type === 'close') { this._ready = 3; sockets.delete(this._id); made = new CloseEvent('close', { code: event.code, reason: event.reason, wasClean: event.clean }); }
          else return;
          const handler = this['on' + event.type];
          if (typeof handler === 'function') handler.call(this, made);
          this.dispatchEvent(made);
        }
      }
      for (const [name, value] of Object.entries({ CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 })) {
        Object.defineProperty(GKWebSocket, name, { value }); Object.defineProperty(GKWebSocket.prototype, name, { value });
      }
      window.__gkWebSocketEvent = (id, event) => { const socket = sockets.get(id); if (socket) socket._event(event); };
      window.WebSocket = GKWebSocket;
    })();
    """
}

/// Owns the web view for one preview and reports its state to the model.
@MainActor
final class TerminalPreviewCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    let bridge: TerminalPreviewBridge
    let model: TerminalPreviewModel
    private var observers: [NSKeyValueObservation] = []
    private let port: Int

    init(host: TerminalHost, session: TerminalSession, port: Int, model: TerminalPreviewModel) {
        bridge = TerminalPreviewBridge(host: host, session: session, port: port)
        self.model = model
        self.port = port
        super.init()
    }

    func makeWebView(start: URL) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(bridge, forURLScheme: TerminalPreviewAddress.scheme)
        configuration.userContentController.add(bridge, name: TerminalPreviewBridge.socketHandler)
        configuration.userContentController.addUserScript(WKUserScript(
            source: TerminalPreviewBridge.socketScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.isInspectable = true
        bridge.webView = web
        model.webView = web
        let model = model
        let port = port
        observers = [
            web.observe(\.url, options: [.initial, .new]) { web, _ in
                MainActor.assumeIsolated {
                    model.address = TerminalPreviewAddress.display(web.url, port: port)
                    if let url = web.url, url.scheme == TerminalPreviewAddress.scheme {
                        model.currentPath = url.path(percentEncoded: true) + (url.query(percentEncoded: true).map { "?\($0)" } ?? "")
                    }
                }
            },
            web.observe(\.canGoBack, options: [.initial, .new]) { web, _ in MainActor.assumeIsolated { model.canGoBack = web.canGoBack } },
            web.observe(\.canGoForward, options: [.initial, .new]) { web, _ in MainActor.assumeIsolated { model.canGoForward = web.canGoForward } },
            web.observe(\.isLoading, options: [.initial, .new]) { web, _ in MainActor.assumeIsolated { model.loading = web.isLoading } },
            web.observe(\.title, options: [.initial, .new]) { web, _ in MainActor.assumeIsolated { model.title = web.title ?? "" } },
        ]
        web.load(URLRequest(url: start))
        return web
    }

    func teardown(_ web: WKWebView) {
        observers.removeAll()
        web.stopLoading()
        web.configuration.userContentController.removeAllUserScripts()
        web.configuration.userContentController.removeScriptMessageHandler(forName: TerminalPreviewBridge.socketHandler)
        bridge.shutdown()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["gkpreview", "about", "blob", "data", "http", "https"].contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        model.failure = nil
        bridge.closeSockets()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }

    private func failed(_ error: Error) {
        let code = (error as NSError).code
        // A navigation replaced by another (a redirect, a new click) is not a failure.
        guard code != NSURLErrorCancelled, code != 102 else { return }
        model.failure = error.localizedDescription
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // A link that wants a new window opens in this one: the preview has a single page.
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable () -> Void) { completionHandler() }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) { completionHandler(false) }
}

#if os(macOS)
struct TerminalPreviewWebView: NSViewRepresentable {
    let host: TerminalHost
    let session: TerminalSession
    let port: Int
    let start: URL
    let model: TerminalPreviewModel

    func makeCoordinator() -> TerminalPreviewCoordinator {
        TerminalPreviewCoordinator(host: host, session: session, port: port, model: model)
    }
    func makeNSView(context: Context) -> WKWebView { context.coordinator.makeWebView(start: start) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: TerminalPreviewCoordinator) { coordinator.teardown(view) }
}
#else
struct TerminalPreviewWebView: UIViewRepresentable {
    let host: TerminalHost
    let session: TerminalSession
    let port: Int
    let start: URL
    let model: TerminalPreviewModel

    func makeCoordinator() -> TerminalPreviewCoordinator {
        TerminalPreviewCoordinator(host: host, session: session, port: port, model: model)
    }
    func makeUIView(context: Context) -> WKWebView { context.coordinator.makeWebView(start: start) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: TerminalPreviewCoordinator) { coordinator.teardown(view) }
}
#endif

/// The preview beside (Mac, iPad) or over (iPhone) the terminal.
struct TerminalPreviewPane: View {
    let host: TerminalHost
    let session: TerminalSession
    let preview: TerminalPreview
    let path: String
    let close: () -> Void
    @State private var model = TerminalPreviewModel()

    private var start: URL? { TerminalPreviewAddress.pageURL(origin: TerminalPreviewAddress.origin(host: host, port: preview.port), pathAndQuery: path) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button("Back", systemImage: "chevron.backward") { model.back() }.disabled(!model.canGoBack)
                Button("Forward", systemImage: "chevron.forward") { model.forward() }.disabled(!model.canGoForward)
                if model.loading {
                    Button("Stop", systemImage: "xmark") { model.stop() }
                } else {
                    Button("Reload", systemImage: "arrow.clockwise") { model.reload() }
                }
                Text(model.address)
                    .font(.callout.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: Capsule())
                    .textSelection(.enabled)
                    .accessibilityLabel("Address \(model.address)")
                if let direct = TerminalPreviewAddress.directURL(host: host, preview: preview, path: model.currentPath) {
                    Button("Open in Browser", systemImage: "safari") {
                        #if os(macOS)
                        NSWorkspace.shared.open(direct)
                        #else
                        UIApplication.shared.open(direct)
                        #endif
                    }
                }
                Button("Close Preview", systemImage: "xmark.circle.fill", action: close)
                    .accessibilityIdentifier("terminal-preview-close")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            if let start {
                TerminalPreviewWebView(host: host, session: session, port: preview.port, start: start, model: model)
                    .overlay(alignment: .top) { if model.loading { ProgressView().controlSize(.small).padding(6) } }
                    .overlay {
                        if let failure = model.failure {
                            ContentUnavailableView("Can’t Load the Preview", systemImage: "exclamationmark.triangle",
                                                   description: Text(failure))
                                .background(.background)
                        }
                    }
            } else {
                ContentUnavailableView("Can’t Open the Preview", systemImage: "exclamationmark.triangle")
            }
        }
        .accessibilityIdentifier("terminal-preview")
    }
}
