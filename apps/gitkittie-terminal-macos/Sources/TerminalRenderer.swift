import SwiftTerm
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ITermScreenCapture: View {
    let data: Data?

    var body: some View {
        Group {
            if let image {
                image.resizable().scaledToFit()
                    .accessibilityLabel("Live iTerm2 screen")
            } else {
                ProgressView()
                    .accessibilityLabel("Waiting for iTerm2 screen")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.black)
    }

    private var image: Image? {
        guard let data else { return nil }
        #if os(macOS)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return UIImage(data: data).map { Image(uiImage: $0) }
        #endif
    }
}

@MainActor
final class TerminalRendererDelegate: NSObject, @preconcurrency TerminalViewDelegate {
    let connection: TerminalConnection
    var hadControl = false
    #if os(iOS)
    var onPinch: ((CGFloat) -> Void)?
    #endif
    private var signInLinkUpdate: Task<Void, Never>?

    init(connection: TerminalConnection) { self.connection = connection }

    func bind(to terminal: TerminalView, signIn: Bool = false) {
        terminal.getTerminal().setCursorStyle(.steadyBlock)
        terminal.terminalDelegate = self
        connection.render { [weak terminal, weak self] data in
            guard let terminal else { return }
            terminal.feed(byteArray: Array(data)[...])
            if signIn { self?.refreshSignInLink(terminal) }
        }
    }

    private func refreshSignInLink(_ view: TerminalView) {
        signInLinkUpdate?.cancel()
        signInLinkUpdate = Task { [weak self, weak view] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let view else { return }
            let terminal = view.getTerminal()
            var url: URL?
            var deviceCode: String?
            for row in (0..<terminal.rows).reversed() {
                guard let line = terminal.getLine(row: row)?.translateToString(trimRight: true) else { continue }
                if deviceCode == nil,
                   let range = line.range(of: #"\b[A-Z0-9]{4,5}-[A-Z0-9]{4,5}\b"#, options: .regularExpression) {
                    deviceCode = String(line[range])
                }
                guard url == nil, let start = line.range(of: "https://", options: .backwards) else { continue }
                let column = line.distance(from: line.startIndex, to: start.lowerBound)
                let cell = Position(col: column, row: row)
                guard let link = terminal.link(at: .screen(cell), mode: .explicitAndImplicit),
                      let candidate = RemoteTerminalView.webURL(link), candidate.scheme?.lowercased() == "https" else { continue }
                url = candidate
            }
            self?.connection.signInURL = url
            self?.connection.signInDeviceCode = url == nil ? nil : deviceCode
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { connection.type(Data(data)) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        Task { connection.resize(columns: newCols, rows: newRows) }
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = RemoteTerminalView.webURL(link) else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
}

final class RemoteTerminalView: TerminalView {
    var nativePaste: ((String) -> Void)?
    var pasteAllowed = false

    static func webURL(_ text: String) -> URL? {
        guard let parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    #if os(macOS)
    private var pendingMouseDown: NSEvent?
    private var selectingLocally = false

    override func mouseDown(with event: NSEvent) {
        pendingMouseDown = nil
        selectingLocally = event.clickCount > 1 || !event.modifierFlags.intersection([.command, .shift]).isEmpty
        if selectingLocally {
            withLocalPointer { super.mouseDown(with: event) }
        } else if allowMouseReporting, getTerminal().mouseMode != .off, !event.modifierFlags.contains(.option) {
            // A click belongs to the terminal program. A drag selects text on this Mac.
            pendingMouseDown = event
        } else {
            super.mouseDown(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let press = pendingMouseDown {
            pendingMouseDown = nil
            selectingLocally = true
            withLocalPointer {
                super.mouseDown(with: press)
                super.mouseDragged(with: press)
            }
        }
        if selectingLocally {
            withLocalPointer { super.mouseDragged(with: event) }
        } else {
            super.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            pendingMouseDown = nil
            selectingLocally = false
        }
        if let press = pendingMouseDown { super.mouseDown(with: press) }
        if selectingLocally {
            withLocalPointer { super.mouseUp(with: event) }
        } else {
            super.mouseUp(with: event)
        }
    }

    private func withLocalPointer(_ action: () -> Void) {
        let reporting = allowMouseReporting
        allowMouseReporting = false
        defer { allowMouseReporting = reporting }
        action()
    }

    override func copy(_ sender: Any) {
        guard selection.active, !selection.getSelectedText().isEmpty else { return }
        super.copy(sender)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard selection.active, !selection.getSelectedText().isEmpty else { return super.menu(for: event) }
        let item = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        item.target = self
        let menu = NSMenu()
        menu.addItem(item)
        return menu
    }

    override func paste(_ sender: Any) {
        guard let nativePaste else { return super.paste(sender) }
        if pasteAllowed, let text = NSPasteboard.general.string(forType: .string) { nativePaste(text) }
    }
    #else
    override var canBecomeFirstResponder: Bool { pasteAllowed && super.canBecomeFirstResponder }

    func sendPaste(_ text: String) {
        let mode = getTerminal().bracketedPasteMode
        let payload = mode ? "\u{1b}[200~\(text)\u{1b}[201~" : text
        send(data: Array(payload.utf8)[...])
    }

    func installLinkTap(delegate: TerminalRendererDelegate) {
        let tap = UITapGestureRecognizer(target: delegate, action: #selector(TerminalRendererDelegate.openTappedLink(_:)))
        tap.delegate = delegate
        for case let existing as UITapGestureRecognizer in gestureRecognizers ?? [] {
            existing.require(toFail: tap)
        }
        addGestureRecognizer(tap)
    }

    func webLink(at point: CGPoint) -> String? {
        let terminal = getTerminal()
        guard let size = cellSizeInPixels(source: terminal), size.width > 0, size.height > 0,
              point.x >= 0, point.y >= 0 else { return nil }
        let scale = window?.contentScaleFactor ?? 1
        let position = Position(col: Int(point.x * scale / CGFloat(size.width)),
                                row: Int(point.y * scale / CGFloat(size.height)))
        guard let link = terminal.link(at: .buffer(position), mode: .explicitAndImplicit),
              Self.webURL(link) != nil else { return nil }
        return link
    }

    override func paste(_ sender: Any?) {
        guard let nativePaste else { return super.paste(sender) }
        if pasteAllowed, let text = UIPasteboard.general.string { nativePaste(text) }
    }
    #endif
}

#if os(iOS)
extension TerminalRendererDelegate: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPinchGestureRecognizer { return onPinch != nil }
        guard let view = gestureRecognizer.view as? RemoteTerminalView else { return false }
        return view.webLink(at: gestureRecognizer.location(in: view)) != nil
    }

    @objc func zoom(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .ended { onPinch?(gesture.scale) }
    }

    @objc func openTappedLink(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view as? RemoteTerminalView,
              let link = view.webLink(at: gesture.location(in: view)) else { return }
        requestOpenLink(source: view, link: link, params: [:])
    }
}
#endif

// Keep standard color slots readable on the dark terminal background. Programs
// can still provide their own palette or specify an RGB color directly.
private let terminalANSIValues: [UInt32] = [
    0x65758F, 0xFF7588, 0x8BDB86, 0xF5C96C, 0x82AEFF, 0xCF9BFF, 0x65D9E8, 0xD9E2F2,
    0x8D9CB7, 0xFF9DA9, 0xB4EBA7, 0xFFE196, 0xAFC9FF, 0xE0B8FF, 0xA7F1F7, 0xFFFFFF
]

private let terminalANSIPalette = terminalANSIValues.map { value in
    let red = UInt16((value >> 16) & 0xff)
    let green = UInt16((value >> 8) & 0xff)
    let blue = UInt16(value & 0xff)
    return SwiftTerm.Color(red8: red, green8: green, blue8: blue)
}

enum TerminalTextSize {
    static let preferenceKey = "terminal.fontSize"
    static let standard = 14
    static let range = 9...32

    static func clamped(_ size: Int) -> Int {
        min(range.upperBound, max(range.lowerBound, size))
    }
}

#if os(macOS)
struct TerminalRenderer: NSViewRepresentable {
    let connection: TerminalConnection
    let nativePaste: ((String) -> Void)?
    var signIn = false
    var fontSize = TerminalTextSize.standard
    func makeCoordinator() -> TerminalRendererDelegate { TerminalRendererDelegate(connection: connection) }
    func makeNSView(context: Context) -> RemoteTerminalView {
        let terminal = RemoteTerminalView(frame: .zero)
        terminal.font = .monospacedSystemFont(ofSize: CGFloat(TerminalTextSize.clamped(fontSize)), weight: .regular)
        terminal.nativeBackgroundColor = NSColor(TerminalChrome.background)
        terminal.nativeForegroundColor = .white
        terminal.installColors(terminalANSIPalette)
        terminal.nativePaste = nativePaste
        terminal.allowMouseReporting = nativePaste == nil && connection.youControl
        context.coordinator.bind(to: terminal, signIn: signIn)
        return terminal
    }
    func updateNSView(_ view: RemoteTerminalView, context: Context) {
        let size = CGFloat(TerminalTextSize.clamped(fontSize))
        if view.font.pointSize != size {
            view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        }
        let hasControl = connection.youControl
        view.nativePaste = nativePaste
        view.pasteAllowed = hasControl
        view.allowMouseReporting = nativePaste == nil && hasControl
        if hasControl && !context.coordinator.hadControl {
            view.window?.makeFirstResponder(view)
        }
        context.coordinator.hadControl = hasControl
    }
}
#else
struct TerminalRenderer: UIViewRepresentable {
    let connection: TerminalConnection
    let nativePaste: ((String) -> Void)?
    var signIn = false
    var fontSize = TerminalTextSize.standard
    let mobileInput: MobileTerminalInput
    let onPinch: ((CGFloat) -> Void)?
    func makeCoordinator() -> TerminalRendererDelegate { TerminalRendererDelegate(connection: connection) }
    func makeUIView(context: Context) -> RemoteTerminalView {
        let terminal = RemoteTerminalView(frame: .zero)
        terminal.font = .monospacedSystemFont(ofSize: CGFloat(TerminalTextSize.clamped(fontSize)), weight: .regular)
        terminal.nativeBackgroundColor = UIColor(MobileTerminalTheme.background)
        terminal.nativeForegroundColor = UIColor(red: 0.91, green: 0.94, blue: 0.98, alpha: 1)
        terminal.installColors(terminalANSIPalette)
        terminal.nativePaste = nativePaste
        terminal.allowMouseReporting = nativePaste == nil && connection.youControl
        mobileInput.bind(terminal)
        context.coordinator.bind(to: terminal, signIn: signIn)
        terminal.installLinkTap(delegate: context.coordinator)
        terminal.accessibilityIdentifier = "terminal-surface"
        context.coordinator.onPinch = onPinch
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(TerminalRendererDelegate.zoom(_:)))
        pinch.delegate = context.coordinator
        terminal.addGestureRecognizer(pinch)
        return terminal
    }
    func updateUIView(_ view: RemoteTerminalView, context: Context) {
        context.coordinator.onPinch = onPinch
        let size = CGFloat(TerminalTextSize.clamped(fontSize))
        if view.font.pointSize != size {
            view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        }
        let hasControl = connection.youControl
        view.nativePaste = nativePaste
        view.pasteAllowed = hasControl
        view.allowMouseReporting = nativePaste == nil && hasControl
        if hasControl != context.coordinator.hadControl {
            Task { @MainActor [weak view] in
                guard let view, connection.youControl == hasControl else { return }
                if hasControl { view.becomeFirstResponder() }
                else if view.isFirstResponder { view.resignFirstResponder() }
            }
        }
        context.coordinator.hadControl = hasControl
    }
}
#endif
