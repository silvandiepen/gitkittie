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
    var acceptedInput = false
    var takeInputOnTyping = false
    var hiddenByChat = false
    var commandFolds: TerminalCommandFolds?
    var collapseCommands = false
    private weak var terminalView: RemoteTerminalView?
    private var foldUpdate: Task<Void, Never>?
    #if os(iOS)
    var onPinch: ((CGFloat) -> Void)?
    var onHistoryDrag: ((TerminalHistoryDrag) -> Void)?
    private var didStartHistoryDrag = false
    var mobileInput: MobileTerminalInput?
    static let wheelGesture = "terminal-wheel"
    private var wheelLastY: CGFloat = 0
    private var wheelRemainder: CGFloat = 0
    private var wheelPoint = CGPoint.zero
    private var wheelVelocity: CGFloat = 0
    private var wheelMomentum: CADisplayLink?
    #endif
    private var signInLinkUpdate: Task<Void, Never>?

    init(connection: TerminalConnection) { self.connection = connection }

    func bind(to terminal: RemoteTerminalView, signIn: Bool = false) {
        terminalView = terminal
        terminal.getTerminal().setCursorStyle(.steadyBlock)
        terminal.terminalDelegate = self
        terminal.sendResponse = { [weak self] data in self?.connection.type(Data(data)) }
        connection.acceptsBracketedPaste = { [weak terminal] in terminal?.getTerminal().bracketedPasteMode == true }
        connection.render { [weak terminal, weak self] data in
            guard let terminal else { return }
            terminal.feed(byteArray: Array(data)[...])
            if signIn { self?.refreshSignInLink(terminal) }
            self?.scheduleCommandFolds()
            #if os(iOS)
            self?.mobileInput?.refreshChoices()
            #endif
        }
    }

    func scheduleCommandFolds() {
        guard foldUpdate == nil, let commandFolds, collapseCommands || commandFolds.layout != nil else { return }
        foldUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard let self else { return }
            foldUpdate = nil
            guard let terminalView else { return }
            commandFolds.update(from: terminalView, enabled: collapseCommands)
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

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        connection.type(Data(data), takeInputOnTyping: takeInputOnTyping)
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        scheduleCommandFolds()
        Task { connection.resize(columns: newCols, rows: newRows) }
        #if os(iOS)
        mobileInput?.refreshChoices()
        #endif
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {
        scheduleCommandFolds()
        #if os(iOS)
        mobileInput?.refreshChoices()
        #endif
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { scheduleCommandFolds() }
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = RemoteTerminalView.webURL(link) else { return }
        // A link to a server on the session's own machine is opened in the preview, through the host.
        if connection.openLocalLink?(url) == true { return }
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

    var sendResponse: ((ArraySlice<UInt8>) -> Void)?

    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        // Replies, focus reports and pointer events must never take input from another device.
        sendResponse?(data)
    }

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
        guard pasteAllowed else { return }
        guard let nativePaste else { return super.paste(sender) }
        if let text = NSPasteboard.general.string(forType: .string) { nativePaste(text) }
    }
    #else
    var acceptsKeyboard = false

    override var canBecomeFirstResponder: Bool { acceptsKeyboard && super.canBecomeFirstResponder }

    /// The terminal program follows the mouse and this device may type, so a wheel step reaches the program.
    var reportsWheel: Bool { allowMouseReporting && getTerminal().mouseMode != .off }

    /// Sends a vertical finger movement to the terminal program as wheel steps, one per text row,
    /// the way the Mac sends a trackpad scroll. Returns false when the program is not following the mouse.
    func sendWheel(points: CGFloat, at point: CGPoint, remainder: inout CGFloat) -> Bool {
        let terminal = getTerminal()
        guard reportsWheel, let size = cellSizeInPixels(source: terminal), size.width > 0, size.height > 0 else { return false }
        let scale = window?.contentScaleFactor ?? 1
        let rowHeight = CGFloat(size.height) / scale
        remainder += points
        let rows = Int(remainder / rowHeight)
        remainder -= CGFloat(rows) * rowHeight
        guard rows != 0 else { return true }
        let column = max(0, min(terminal.cols - 1, Int(point.x * scale / CGFloat(size.width))))
        let row = max(0, min(terminal.rows - 1, Int((point.y - contentOffset.y) * scale / CGFloat(size.height))))
        // Moving the finger down reveals older output, which is the wheel turning up.
        let flags = terminal.encodeButton(button: rows > 0 ? 4 : 5, release: false, shift: false, meta: false, control: false)
        for _ in 0..<min(abs(rows), 40) { terminal.sendEvent(buttonFlags: flags, x: column, y: row) }
        return true
    }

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
        guard pasteAllowed else { return }
        guard let nativePaste else { return super.paste(sender) }
        if let text = UIPasteboard.general.string { nativePaste(text) }
    }
    #endif
}

#if os(iOS)
extension TerminalRendererDelegate: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPinchGestureRecognizer { return onPinch != nil }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            guard let view = pan.view as? RemoteTerminalView else { return false }
            let motion = pan.translation(in: view.window)
            if pan.name == Self.wheelGesture { return view.reportsWheel && abs(motion.y) > abs(motion.x) }
            // A program that follows the mouse scrolls its own view. Host history is for the others.
            guard onHistoryDrag != nil, !view.reportsWheel else { return false }
            let needsHostHistory = !view.canScroll || view.scrollPosition <= 0
            return needsHostHistory && motion.y > abs(motion.x)
        }
        guard let view = gestureRecognizer.view as? RemoteTerminalView else { return false }
        return view.webLink(at: gestureRecognizer.location(in: view)) != nil
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        // The wheel and history drags never begin for the same touch, so neither waits for the other.
        gesture is UIPanGestureRecognizer && other is UIPanGestureRecognizer && gesture.view === other.view
            && (other.delegate as AnyObject?) !== self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        stopWheelMomentum()
        return true
    }

    @objc func scrollProgram(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view as? RemoteTerminalView else { return }
        switch gesture.state {
        case .began:
            stopWheelMomentum()
            wheelLastY = 0
            wheelRemainder = 0
        case .changed:
            let y = gesture.translation(in: view).y
            wheelPoint = gesture.location(in: view)
            _ = view.sendWheel(points: y - wheelLastY, at: wheelPoint, remainder: &wheelRemainder)
            wheelLastY = y
        case .ended:
            wheelVelocity = gesture.velocity(in: view).y
            guard abs(wheelVelocity) > 150 else { return }
            let momentum = CADisplayLink(target: self, selector: #selector(coastWheel(_:)))
            momentum.add(to: .main, forMode: .common)
            wheelMomentum = momentum
        default:
            break
        }
    }

    @objc private func coastWheel(_ link: CADisplayLink) {
        let interval = link.targetTimestamp - link.timestamp
        guard let terminalView, abs(wheelVelocity) > 40,
              terminalView.sendWheel(points: wheelVelocity * interval, at: wheelPoint, remainder: &wheelRemainder) else {
            stopWheelMomentum()
            return
        }
        // The deceleration of a system scroll view.
        wheelVelocity *= pow(0.998, interval * 1000)
    }

    private func stopWheelMomentum() {
        wheelMomentum?.invalidate()
        wheelMomentum = nil
    }

    @objc func dragIntoHistory(_ gesture: UIPanGestureRecognizer) {
        let distance = max(0, gesture.translation(in: gesture.view?.window).y)
        switch gesture.state {
        case .changed:
            guard didStartHistoryDrag || distance >= 12 else { return }
            didStartHistoryDrag = true
            onHistoryDrag?(TerminalHistoryDrag(distance: distance, isDragging: true))
        case .ended, .cancelled:
            guard didStartHistoryDrag else { return }
            didStartHistoryDrag = false
            onHistoryDrag?(TerminalHistoryDrag(distance: distance, isDragging: false))
        default:
            break
        }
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

/// Claude Code paints the line that holds the user's own message with 256-colour background 237, a grey that
/// looks dull on this terminal. xterm's own OSC 4 sequence redefines one palette entry; SwiftTerm supports it, so
/// the entry becomes a dark blue of the app's accent family (the foreground stays light on it). This is not
/// possible for Codex: it paints its message line with a fixed truecolor value (`48;2;68;68;68`), which SwiftTerm
/// draws as sent and gives no hook to remap.
private let userMessageBackground = (index: 237, red: 0x1F, green: 0x3C, blue: 0x6E)

extension RemoteTerminalView {
    func tintUserMessages() {
        let color = userMessageBackground
        let hex = [color.red, color.green, color.blue].map { String(format: "%02x", $0) }.joined(separator: "/")
        feed(text: "\u{1b}]4;\(color.index);rgb:\(hex)\u{1b}\\")
    }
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
    let commandFolds: TerminalCommandFolds
    let collapseCommands: Bool
    let takeInputOnTyping: Bool
    /// The chat covers the terminal, so keyboard focus belongs to the chat composer.
    var chatShown = false
    func makeCoordinator() -> TerminalRendererDelegate { TerminalRendererDelegate(connection: connection) }
    func makeNSView(context: Context) -> RemoteTerminalView {
        let terminal = RemoteTerminalView(frame: .zero)
        terminal.font = .monospacedSystemFont(ofSize: CGFloat(TerminalTextSize.clamped(fontSize)), weight: .regular)
        terminal.nativeBackgroundColor = NSColor(TerminalChrome.background)
        terminal.nativeForegroundColor = .white
        terminal.installColors(terminalANSIPalette)
        terminal.tintUserMessages()
        terminal.nativePaste = nativePaste
        terminal.allowMouseReporting = nativePaste == nil && connection.youControl
        context.coordinator.bind(to: terminal, signIn: signIn)
        // The emulator draws its own scroller, not an NSScrollView: make it the same thin overlay as the rest.
        for case let scroller as NSScroller in terminal.subviews { ThinScrollerStyle.apply(to: scroller) }
        return terminal
    }
    func updateNSView(_ view: RemoteTerminalView, context: Context) {
        let size = CGFloat(TerminalTextSize.clamped(fontSize))
        if view.font.pointSize != size {
            view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        }
        let hasControl = connection.youControl
        let acceptsInput = !chatShown && (hasControl || takeInputOnTyping)
        context.coordinator.takeInputOnTyping = takeInputOnTyping && !chatShown
        view.nativePaste = nativePaste
        view.pasteAllowed = hasControl
        view.allowMouseReporting = nativePaste == nil && hasControl
        // While the chat is shown the composer owns the keyboard; coming back gives it to the terminal.
        let wasHiddenByChat = context.coordinator.hiddenByChat
        context.coordinator.hiddenByChat = chatShown
        if chatShown {
            if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
        } else if acceptsInput && (!context.coordinator.acceptedInput || wasHiddenByChat) {
            view.window?.makeFirstResponder(view)
        }
        context.coordinator.acceptedInput = acceptsInput
        context.coordinator.commandFolds = commandFolds
        context.coordinator.collapseCommands = collapseCommands
        context.coordinator.scheduleCommandFolds()
    }
}
#else
struct TerminalRenderer: UIViewRepresentable {
    let connection: TerminalConnection
    let nativePaste: ((String) -> Void)?
    var signIn = false
    var fontSize = TerminalTextSize.standard
    let commandFolds: TerminalCommandFolds
    let collapseCommands: Bool
    let takeInputOnTyping: Bool
    let mobileInput: MobileTerminalInput
    let isShowingHistory: Bool
    let onPinch: ((CGFloat) -> Void)?
    let onHistoryDrag: ((TerminalHistoryDrag) -> Void)?
    func makeCoordinator() -> TerminalRendererDelegate { TerminalRendererDelegate(connection: connection) }
    func makeUIView(context: Context) -> RemoteTerminalView {
        let terminal = RemoteTerminalView(frame: .zero)
        terminal.font = .monospacedSystemFont(ofSize: CGFloat(TerminalTextSize.clamped(fontSize)), weight: .regular)
        terminal.nativeBackgroundColor = UIColor(MobileTerminalTheme.background)
        terminal.nativeForegroundColor = UIColor(red: 0.91, green: 0.94, blue: 0.98, alpha: 1)
        terminal.installColors(terminalANSIPalette)
        terminal.tintUserMessages()
        terminal.nativePaste = nativePaste
        terminal.allowMouseReporting = nativePaste == nil && connection.youControl
        mobileInput.bind(terminal)
        context.coordinator.mobileInput = mobileInput
        context.coordinator.bind(to: terminal, signIn: signIn)
        terminal.installLinkTap(delegate: context.coordinator)
        terminal.accessibilityIdentifier = "terminal-surface"
        context.coordinator.onPinch = onPinch
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(TerminalRendererDelegate.zoom(_:)))
        pinch.delegate = context.coordinator
        terminal.addGestureRecognizer(pinch)
        let history = UIPanGestureRecognizer(target: context.coordinator,
                                             action: #selector(TerminalRendererDelegate.dragIntoHistory(_:)))
        history.delegate = context.coordinator
        history.maximumNumberOfTouches = 1
        history.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        terminal.addGestureRecognizer(history)
        terminal.panGestureRecognizer.require(toFail: history)
        let wheel = UIPanGestureRecognizer(target: context.coordinator,
                                           action: #selector(TerminalRendererDelegate.scrollProgram(_:)))
        wheel.name = TerminalRendererDelegate.wheelGesture
        wheel.delegate = context.coordinator
        wheel.maximumNumberOfTouches = 1
        // A trackpad or mouse wheel connected to an iPad scrolls the same way.
        wheel.allowedScrollTypesMask = .all
        terminal.addGestureRecognizer(wheel)
        terminal.panGestureRecognizer.require(toFail: wheel)
        return terminal
    }
    func updateUIView(_ view: RemoteTerminalView, context: Context) {
        context.coordinator.onPinch = onPinch
        context.coordinator.onHistoryDrag = onHistoryDrag
        let size = CGFloat(TerminalTextSize.clamped(fontSize))
        if view.font.pointSize != size {
            view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        }
        let acceptsInput = (connection.youControl || takeInputOnTyping) && !isShowingHistory
        context.coordinator.takeInputOnTyping = takeInputOnTyping && !isShowingHistory
        view.nativePaste = nativePaste
        view.acceptsKeyboard = acceptsInput
        view.pasteAllowed = connection.youControl && !isShowingHistory
        view.allowMouseReporting = nativePaste == nil && view.pasteAllowed
        if acceptsInput != context.coordinator.acceptedInput {
            Task { @MainActor [weak view] in
                guard let view, view.acceptsKeyboard == acceptsInput else { return }
                if acceptsInput { _ = view.becomeFirstResponder() }
                else if view.isFirstResponder { _ = view.resignFirstResponder() }
            }
        }
        context.coordinator.acceptedInput = acceptsInput
        context.coordinator.commandFolds = commandFolds
        context.coordinator.collapseCommands = collapseCommands
        context.coordinator.scheduleCommandFolds()
    }
}
#endif
