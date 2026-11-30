import SwiftUI

struct TerminalHistoryView: View {
    let host: TerminalHost
    let session: TerminalSession
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var search = ""
    @State private var error: String?
    @State private var revision = 0
    @State private var loaded = false

    private struct History: Decodable { let lines: [String] }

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
            guard var url = URLComponents(url: host.endpoint("history"), resolvingAgainstBaseURL: false) else {
                throw TerminalHostError.invalidAddress
            }
            url.queryItems = [URLQueryItem(name: "socket", value: session.socket),
                              URLQueryItem(name: "id", value: session.id),
                              URLQueryItem(name: "generation", value: session.generation)]
            guard let endpoint = url.url else { throw TerminalHostError.invalidAddress }
            let response: History = try await TerminalHTTP.fetch(TerminalHTTP.request(endpoint, hostID: host.id), on: host)
            let nonblank: (String) -> Bool = { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if let first = response.lines.firstIndex(where: nonblank),
               let last = response.lines.lastIndex(where: nonblank) {
                lines = Array(response.lines[first...last])
            } else {
                lines = []
            }
            loaded = true
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
