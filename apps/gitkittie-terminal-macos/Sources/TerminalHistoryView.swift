import SwiftUI
#if os(iOS)
import UIKit
#endif

struct TerminalHistoryView: View {
    let host: TerminalHost
    let session: TerminalSession
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var search = ""
    @State private var error: String?
    @State private var revision = 0
    @State private var loaded = false

    private var visibleLines: [(offset: Int, element: String)] {
        let indexed = lines.enumerated()
        if search.isEmpty { return Array(indexed) }
        return indexed.filter { $0.element.localizedCaseInsensitiveContains(search) }
    }

    #if os(macOS)
    private let background = TerminalChrome.background
    private let searchBackground = TerminalChrome.chrome
    #else
    private let background = MobileTerminalTheme.background
    private let searchBackground = MobileTerminalTheme.surface
    #endif

    var body: some View {
        TerminalSheet(title: "Scrollback") {
            let results = visibleLines
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search scrollback", text: $search)
                        .textFieldStyle(.plain)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    if !search.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(searchBackground, in: RoundedRectangle(cornerRadius: 9))

                if let error {
                    ContentUnavailableView("Scrollback Unavailable", systemImage: "exclamationmark.circle",
                                           description: Text(error))
                } else if !loaded {
                    ProgressView("Loading scrollback…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.isEmpty {
                    ContentUnavailableView(search.isEmpty ? "No Scrollback" : "No Matches",
                                           systemImage: search.isEmpty ? "terminal" : "magnifyingglass")
                } else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(results, id: \.offset) { row in
                                    Text(verbatim: row.element.isEmpty ? " " : row.element)
                                        .font(.system(.footnote, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Color.clear.frame(height: 1).id("latest")
                            }
                        }
                        .defaultScrollAnchor(search.isEmpty ? .bottom : .top)
                        .id(search.isEmpty)
                        if search.isEmpty {
                            Button("Jump to Latest", systemImage: "arrow.down.to.line") {
                                withAnimation { scroll.scrollTo("latest", anchor: .bottom) }
                            }
                            .font(.footnote)
                        }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(background)
        } secondary: {
            Button("Reload", systemImage: "arrow.clockwise") { revision += 1 }.disabled(!loaded && error == nil)
        } primary: {
            Button("Done") { dismiss() }
        }
        .task(id: revision) { await load() }
        #if os(macOS)
        .frame(minWidth: 550, minHeight: 410)
        #endif
    }

    private func load() async {
        error = nil
        loaded = false
        do {
            lines = try await TerminalHistory.load(host: host, session: session)
            loaded = true
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private enum TerminalHistory {
    private struct Response: Decodable { let lines: [String] }

    static func load(host: TerminalHost, session: TerminalSession) async throws -> [String] {
        guard var url = URLComponents(url: host.endpoint("history"), resolvingAgainstBaseURL: false) else {
            throw TerminalHostError.invalidAddress
        }
        url.queryItems = [URLQueryItem(name: "socket", value: session.socket),
                          URLQueryItem(name: "id", value: session.id),
                          URLQueryItem(name: "generation", value: session.generation)]
        guard let endpoint = url.url else { throw TerminalHostError.invalidAddress }
        let response: Response = try await TerminalHTTP.fetch(TerminalHTTP.request(endpoint, hostID: host.id), on: host)
        let nonblank: (String) -> Bool = { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let first = response.lines.firstIndex(where: nonblank),
              let last = response.lines.lastIndex(where: nonblank) else { return [] }
        return Array(response.lines[first...last])
    }
}

#if os(iOS)
struct TerminalHistoryDrag: Equatable {
    let distance: CGFloat
    let isDragging: Bool
}

struct InlineTerminalHistory: View {
    let host: TerminalHost
    let session: TerminalSession
    let fontSize: Int
    let distance: CGFloat
    let returnToLive: () -> Void

    @State private var text: String?
    @State private var error: String?

    var body: some View {
        Group {
            if let text, !text.isEmpty {
                TerminalHistoryText(text: text, fontSize: fontSize, distance: distance, returnToLive: returnToLive)
            } else if let error {
                ContentUnavailableView("Scrollback Unavailable", systemImage: "exclamationmark.circle",
                                       description: Text(error))
            } else if text != nil {
                ContentUnavailableView("No Scrollback", systemImage: "terminal")
            } else {
                ProgressView("Loading scrollback…")
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(text == nil && error == nil ? Color.clear : MobileTerminalTheme.background)
        .task {
            do {
                let lines = try await TerminalHistory.load(host: host, session: session)
                guard !Task.isCancelled else { return }
                text = lines.joined(separator: "\n")
            }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct TerminalHistoryText: UIViewRepresentable {
    let text: String
    let fontSize: Int
    let distance: CGFloat
    let returnToLive: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> HistoryViewport {
        let view = HistoryViewport(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.contentInsetAdjustmentBehavior = .never
        view.textContainerInset = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        view.backgroundColor = UIColor(MobileTerminalTheme.background)
        view.textColor = UIColor(red: 0.91, green: 0.94, blue: 0.98, alpha: 1)
        view.accessibilityLabel = "Terminal output"
        view.accessibilityIdentifier = "inline-terminal-scrollback"
        return view
    }

    func updateUIView(_ view: HistoryViewport, context: Context) {
        context.coordinator.returnToLive = returnToLive
        let size = CGFloat(fontSize)
        if view.font?.pointSize != size { view.font = .monospacedSystemFont(ofSize: size, weight: .regular) }
        if view.text != text { view.text = text }
        view.updateDistance(distance)
    }

    final class HistoryViewport: UITextView {
        private var lastDistance: CGFloat?
        private var pendingDistance: CGFloat?
        private var laidOutSize: CGSize?

        var bottomOffset: CGFloat { max(0, contentSize.height - bounds.height) }

        func updateDistance(_ distance: CGFloat) {
            guard lastDistance != distance else { return }
            lastDistance = distance
            pendingDistance = distance
            setNeedsLayout()
        }

        override func layoutSubviews() {
            let distanceBeforeResize = laidOutSize.flatMap { size in
                size == bounds.size ? nil : max(0, contentSize.height - size.height - contentOffset.y)
            }
            super.layoutSubviews()
            guard !bounds.isEmpty else { return }
            laidOutSize = bounds.size
            guard let distance = pendingDistance ?? distanceBeforeResize else { return }
            pendingDistance = nil
            layoutManager.ensureLayout(for: textContainer)
            setContentOffset(CGPoint(x: 0, y: max(0, bottomOffset - distance)), animated: false)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var returnToLive: (() -> Void)?

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
            if !willDecelerate { returnIfAtBottom(scrollView) }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            returnIfAtBottom(scrollView)
        }

        private func returnIfAtBottom(_ scrollView: UIScrollView) {
            guard let view = scrollView as? HistoryViewport, view.contentOffset.y >= view.bottomOffset - 1 else { return }
            returnToLive?()
        }
    }
}
#endif
