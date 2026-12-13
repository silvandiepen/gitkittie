import SwiftUI
import WebKit

/// The bar above the keyboard while a task's notes are edited (GITKITTIE-200): arrow keys to
/// move the cursor without aiming a finger, and the formats used most. It drives the page
/// through the editor's own bridge (`lezinBridge.applyFormat`) and the page's selection, so
/// the editor files copied from Lezin stay as they are.
@MainActor @Observable
final class RichEditorKeys {
    /// The page being edited; set by the editor.
    @ObservationIgnored weak var webView: WKWebView?
    /// The cursor is in the page (the keyboard is up for it).
    var isEditing = false

    enum Move: String { case left, right, up, down }

    func move(_ direction: Move) {
        let (way, unit) = switch direction {
        case .left: ("backward", "character")
        case .right: ("forward", "character")
        case .up: ("backward", "line")
        case .down: ("forward", "line")
        }
        run("const s = window.getSelection(); if (s && s.rangeCount) { s.modify('move', way, unit); }",
            ["way": way, "unit": unit])
    }

    /// One of the bridge's formats: bold, italic, code, strikethrough, heading2, bulletList,
    /// orderedList, quote, plainText.
    func format(_ name: String) {
        run("window.lezinBridge && window.lezinBridge.applyFormat(name)", ["name": name])
    }

    func done() {
        run("document.activeElement && document.activeElement.blur()", [:])
        #if canImport(UIKit)
        webView?.endEditing(true)
        #endif
    }

    private func run(_ script: String, _ arguments: [String: Any]) {
        guard let webView else { return }
        webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { _ in }
    }
}

#if canImport(UIKit)
/// The keys themselves: a row of small round buttons on the keyboard's edge.
struct RichEditorKeyBar: View {
    let keys: RichEditorKeys

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    key("arrow.left", "Move left") { keys.move(.left) }
                    key("arrow.right", "Move right") { keys.move(.right) }
                    key("arrow.up", "Move up a line") { keys.move(.up) }
                    key("arrow.down", "Move down a line") { keys.move(.down) }
                    Divider().frame(height: 22).padding(.horizontal, 2)
                    key("bold", "Bold") { keys.format("bold") }
                    key("italic", "Italic") { keys.format("italic") }
                    key("list.bullet", "Bulleted list") { keys.format("bulletList") }
                    key("list.number", "Numbered list") { keys.format("orderedList") }
                    key("textformat.size", "Heading") { keys.format("heading2") }
                    key("text.quote", "Quote") { keys.format("quote") }
                    key("chevron.left.forwardslash.chevron.right", "Code") { keys.format("code") }
                }
                .padding(.horizontal, 10)
            }
            key("keyboard.chevron.compact.down", "Done editing") { keys.done() }
                .padding(.trailing, 10)
        }
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityIdentifier("editorKeyBar")
    }

    private func key(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 38, height: 34)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(.enabled)
        .accessibilityLabel(label)
    }
}
#endif
