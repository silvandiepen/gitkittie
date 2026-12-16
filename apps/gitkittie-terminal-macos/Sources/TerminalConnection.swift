import Foundation
import Observation

struct TerminalAttachmentRecovery {
    private var retriesRemaining = 0
    private var disconnectedAt: Date?

    mutating func ended(wasConnected: Bool, at time: Date) {
        if wasConnected { retriesRemaining = 3 }
        disconnectedAt = retriesRemaining > 0 ? time : nil
    }

    mutating func confirmSession(at time: Date?, reachable: Bool) -> Bool {
        guard reachable, let time, let disconnectedAt, time > disconnectedAt else { return false }
        retriesRemaining -= 1
        self.disconnectedAt = nil
        return true
    }
}

/// How long to wait before attaching again after an attachment ended without the user asking: 1, 2, 4, 8 s, then every
/// 15 s for as long as the pane is open. A host that restarted, a network that changed or a sleeping Mac all end an
/// attachment; the pane must find its way back by itself instead of sitting on a dead screen until the next inventory.
struct TerminalReconnectBackoff {
    static let delays: [TimeInterval] = [1, 2, 4, 8, 15]
    private(set) var failures = 0
    /// "Keep Trying": a steady 5 s from now on, with no more diagnosis.
    private(set) var keepsTrying = false

    mutating func nextDelay() -> TimeInterval {
        defer { failures += 1 }
        if keepsTrying { return 5 }
        return Self.delays[min(failures, Self.delays.count - 1)]
    }

    mutating func keepTrying() { keepsTrying = true }

    mutating func reset() {
        failures = 0
        keepsTrying = false
    }
}

@MainActor
@Observable final class TerminalConnection {
    nonisolated static let takeInputOnTypingKey = "terminal.takeInputOnTyping"
    /// Take input when the session is focused (opened, brought to the front, clicked or tapped),
    /// also from another device that has it.
    nonisolated static let takeInputOnFocusKey = "terminal.takeInputOnFocus"

    private(set) var controller: String?
    private(set) var youControl = false
    private(set) var restoreInput = false
    private(set) var mayControl = false
    private(set) var mayRestart = false
    private(set) var connected = false
    private(set) var wasConnected = false
    /// The host ended this attachment because the session carries on as a new one (an account switch): retrying the
    /// same session cannot work, the pane has to find its successor.
    private(set) var replaced = false
    private(set) var problem: String?
    private(set) var hasViewport = false
    private(set) var screenCapture: Data?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var output: ((Data) -> Void)?
    @ObservationIgnored private var buffered = Data()
    @ObservationIgnored private var writer: Task<Bool, Never>?
    @ObservationIgnored private var livenessProbe: UUID?
    @ObservationIgnored private var revision = -1
    @ObservationIgnored private var pendingTyping = Data()
    @ObservationIgnored private var typingTimeout: Task<Void, Never>?
    /// Asks the rendering terminal whether its program accepts a bracketed paste; set by the renderer.
    @ObservationIgnored var acceptsBracketedPaste: (() -> Bool)?
    @ObservationIgnored private var columns = 80
    @ObservationIgnored private var rows = 24

    private struct Controller: Decodable {
        let name: String?
        let revision: Int
        let you_control: Bool
        let may_control: Bool
        let may_restart: Bool?
    }

    /// The close reason the host gives when it ends attachments because the session continues as another one.
    nonisolated static let replacedReason = "session-replaced"

    func run(host: TerminalHost, target: TerminalSession, requestInput: Bool = false) async {
        let session = TerminalHTTP.dedicatedClient(for: host)
        defer { if host.certificateSHA256 != nil { session.invalidateAndCancel() } }
        let stream: URLSessionWebSocketTask
        do {
            stream = session.webSocketTask(with: try TerminalHTTP.request(
                host.endpoint("attach", session: target, columns: columns, rows: rows), hostID: host.id))
        } catch {
            problem = error.localizedDescription
            return
        }
        if target.isNativeITerm { stream.maximumMessageSize = 16 * 1024 * 1024 }
        cancelTypingHandoff()
        socket = stream
        revision = -1
        controller = nil
        connected = false
        youControl = false
        mayControl = false
        mayRestart = false
        problem = nil
        replaced = false
        TerminalOpenTrace.mark("attach-request")
        stream.resume()
        defer {
            stream.cancel(with: .goingAway, reason: nil)
            if socket === stream {
                cancelTypingHandoff()
                writer?.cancel()
                writer = nil
                socket = nil
                connected = false
                youControl = false
            }
        }
        do {
            while !Task.isCancelled {
                let message = try await withTaskCancellationHandler {
                    try await stream.receive()
                } onCancel: {
                    stream.cancel(with: .goingAway, reason: nil)
                }
                guard socket === stream else { return }
                switch message {
                case .data(let data):
                    TerminalOpenTrace.mark("first-bytes")
                    if target.isNativeITerm { screenCapture = data }
                    else if let output {
                        output(data)
                        TerminalOpenTrace.mark("first-render")
                    }
                    else if buffered.count + data.count <= 512 * 1024 { buffered.append(data) }
                    else {
                        problem = "The terminal renderer could not keep up with the host."
                        return
                    }
                case .string(let text):
                    let state = try JSONDecoder().decode(Controller.self, from: Data(text.utf8))
                    TerminalOpenTrace.mark("controller")
                    if state.revision >= revision {
                        let firstState = !connected
                        revision = state.revision
                        connected = true
                        wasConnected = true
                        controller = state.name
                        if state.you_control && !youControl { restoreInput = true }
                        if !state.you_control && youControl { restoreInput = false }
                        youControl = state.you_control
                        mayControl = state.may_control
                        mayRestart = state.may_restart ?? false
                        if !mayControl {
                            cancelTypingHandoff()
                        } else if youControl, !pendingTyping.isEmpty {
                            let queued = pendingTyping
                            cancelTypingHandoff()
                            type(queued)
                        }
                        if firstState {
                            sendViewport()
                            if requestInput && state.may_control && state.name == nil {
                                sendControl(["type": "take_control_if_free"])
                            }
                        }
                    }
                @unknown default: break
                }
            }
        } catch {
            if !Task.isCancelled, socket === stream, stream.closeCode == .goingAway,
               stream.closeReason.map({ String(decoding: $0, as: UTF8.self) }) == Self.replacedReason {
                replaced = true
            } else if !Task.isCancelled, socket === stream, problem == nil {
                problem = "Attachment ended. \(error.localizedDescription)"
            }
        }
    }

    func render(_ output: ((Data) -> Void)?) {
        self.output = output
        if let output, !buffered.isEmpty {
            output(buffered)
            TerminalOpenTrace.mark("first-render")
            buffered.removeAll(keepingCapacity: false)
        }
    }

    /// Set by the session view: takes a clicked link and returns true when it points at the session's own machine
    /// (localhost) and so is the view's to open, as a preview.
    @ObservationIgnored var openLocalLink: ((URL) -> Bool)?

    var signInURL: URL?
    var signInDeviceCode: String?

    func takeControl() { sendControl(["type": "take_control"]) }

    /// The session was focused: take input unless it is already this device's or may not be.
    func takeControlOnFocus() {
        guard connected, mayControl, !youControl else { return }
        takeControl()
    }
    func releaseControl() {
        cancelTypingHandoff()
        restoreInput = false
        sendControl(["type": "release_control"])
    }

    func verifyConnection() async {
        guard let socket, connected else { return }
        let probe = UUID()
        livenessProbe = probe
        socket.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, self.socket === socket, self.livenessProbe == probe else { return }
                self.livenessProbe = nil
                if error != nil { socket.cancel(with: .goingAway, reason: nil) }
            }
        }
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
        guard self.socket === socket, livenessProbe == probe else { return }
        livenessProbe = nil
        socket.cancel(with: .goingAway, reason: nil)
    }

    func sendDraft(_ bytes: Data) async -> Bool {
        guard !bytes.isEmpty, bytes.count <= 8192,
              let delivery = enqueue(.data(bytes), requiresControl: true) else { return false }
        return await delivery.value
    }

    func resize(columns: Int, rows: Int) {
        guard (2...500).contains(columns), (2...300).contains(rows),
              !hasViewport || self.columns != columns || self.rows != rows else { return }
        self.columns = columns
        self.rows = rows
        hasViewport = true
        sendViewport()
    }

    private func sendViewport() {
        sendControl(["type": "resize", "columns": columns, "rows": rows])
    }

    func type(_ bytes: Data, takeInputOnTyping: Bool = false) {
        guard !bytes.isEmpty else { return }
        guard youControl else {
            if takeInputOnTyping && connected && mayControl { requestTypingHandoff(for: bytes) }
            return
        }
        for offset in stride(from: 0, to: bytes.count, by: 8192) {
            send(.data(bytes.subdata(in: offset..<min(offset + 8192, bytes.count))), requiresControl: true)
        }
    }

    private func requestTypingHandoff(for bytes: Data) {
        let remaining = 8192 - pendingTyping.count
        // Drop the buffer rather than send a partial key sequence or bracketed paste.
        guard bytes.count <= remaining else { cancelTypingHandoff(); return }
        pendingTyping.append(bytes)
        guard typingTimeout == nil else { return }
        takeControl()
        typingTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            self?.cancelTypingHandoff()
        }
    }

    func cancelTypingHandoff() {
        typingTimeout?.cancel()
        typingTimeout = nil
        pendingTyping.removeAll(keepingCapacity: false)
    }

    private func sendControl(_ message: [String: Any], requiresControl: Bool = false) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        send(.string(String(decoding: data, as: UTF8.self)), requiresControl: requiresControl)
    }

    private func send(_ message: URLSessionWebSocketTask.Message, requiresControl: Bool) {
        _ = enqueue(message, requiresControl: requiresControl)
    }

    private func enqueue(_ message: URLSessionWebSocketTask.Message, requiresControl: Bool) -> Task<Bool, Never>? {
        guard let socket, connected, !requiresControl || youControl else { return nil }
        let previous = writer
        let sentUnder = revision
        let delivery = Task { [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled, self.socket === socket,
                  !requiresControl || (youControl && revision == sentUnder) else { return false }
            do {
                try await socket.send(message)
                return true
            }
            catch {
                if self.socket === socket {
                    problem = "Couldn’t send input. The attachment ended."
                    socket.cancel(with: .goingAway, reason: nil)
                }
                return false
            }
        }
        writer = delivery
        return delivery
    }
}
