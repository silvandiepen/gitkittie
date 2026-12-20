#if os(iOS)
import GitKittieShelf
import Observation
import SwiftUI

/// Updates for Agents on iPhone and iPad from GitKittie Shelf: the newest iOS build of `gitkittie-terminal` on the dev
/// channel, offered when its build number is above the running one, installed with Shelf's signed install link.
/// Agents signs in to the shelf as its own device, with a login link (`shelf login-link`, or Devices on the shelf's site).
@MainActor
@Observable final class TerminalShelfUpdates {
    static let app = "gitkittie-terminal"
    static let channel = "dev"
    /// How often the app asks at most, when it comes to the front.
    static let interval: TimeInterval = 15 * 60

    @ObservationIgnored private let store = ShelfTokenStore(service: "app.hakobs.gitkittie.terminal.shelf")
    @ObservationIgnored private var lastCheck: Date?
    /// Who this app is on the shelf; nil when it has not signed in. The token itself is never kept in view state.
    private(set) var signedInAs: String?
    private(set) var server: URL?
    private(set) var available: ShelfBuild?
    private(set) var checking = false
    private(set) var installing = false
    private(set) var problem: String?

    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"

    init() {
        do {
            let saved = try store.read()
            signedInAs = saved?.name
            server = saved?.server
        } catch {
            problem = "The shelf sign-in could not be read: \(error.localizedDescription)"
        }
    }

    func signIn(with text: String) async {
        guard let link = ShelfLoginLink(text) else {
            problem = "Paste the whole login link, starting with https:// and ending in shelf_link_…"
            return
        }
        problem = nil
        do {
            let result = try await ShelfClient.signIn(link, platform: .ios)
            try store.save(.init(server: link.origin, token: result.token, name: result.name))
            signedInAs = result.name
            server = link.origin
            await check(force: true)
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Revokes this device on the shelf, then forgets it here. Offline, the sign-in stays so it can be revoked later.
    func signOut() async {
        do {
            if let client = try client() { try await client.signOut() }
            try store.delete()
            signedInAs = nil
            server = nil
            available = nil
            problem = nil
        } catch let error as ShelfError where error.isUnauthorized {
            try? store.delete()
            signedInAs = nil
            server = nil
            available = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Asks the shelf for the newest build, at most every `interval` unless `force`.
    func check(force: Bool = false) async {
        guard !checking, let client = try? client() else { return }
        if !force, let lastCheck, Date.now.timeIntervalSince(lastCheck) < Self.interval { return }
        checking = true
        defer { checking = false }
        do {
            available = try await newer(from: client)
            lastCheck = .now
            problem = nil
        } catch let error as ShelfError {
            problem = error.message
            if error.isUnauthorized { available = nil }
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Opens a fresh install link (the one from the last check may have expired). iOS asks to install, then replaces
    /// the running app.
    func install(_ open: OpenURLAction) async {
        guard !installing, let client = try? client() else { return }
        installing = true
        defer { installing = false }
        do {
            guard let build = try await newer(from: client) else {
                available = nil
                return
            }
            available = build
            guard let link = build.installUrl else {
                problem = "The shelf has no install link for this build."
                return
            }
            open(link)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func client() throws -> ShelfClient? {
        guard let saved = try store.read() else { return nil }
        return ShelfClient(baseURL: saved.server, token: saved.token)
    }

    private func newer(from client: ShelfClient) async throws -> ShelfBuild? {
        let builds = try await client.builds(app: Self.app, channel: Self.channel)
        guard let newest = ShelfUpdates.newest(builds, for: .ios), ShelfUpdates.isNewer(newest.build, than: current) else { return nil }
        return newest
    }
}

/// At the top of the session list when the shelf has a newer Agents.
struct TerminalShelfUpdateBar: View {
    let updates: TerminalShelfUpdates
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let build = updates.available {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.title2)
                    .foregroundStyle(MobileTerminalTheme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Agents \(build.version) (\(build.build)) is ready").font(.subheadline.weight(.semibold))
                    Text([build.branch, build.date.formatted(.relative(presentation: .named))].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    Task { await updates.install(openURL) }
                } label: {
                    if updates.installing { ProgressView() } else { Text("Update").fontWeight(.semibold) }
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(MobileTerminalTheme.background)
                .accessibilityIdentifier("terminal-shelf-update")
            }
            .padding(.vertical, 4)
            .listRowBackground(MobileTerminalTheme.surface)
        }
    }
}

/// Sign in to the shelf and see the update state.
struct TerminalShelfSettings: View {
    let updates: TerminalShelfUpdates
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var link = ""
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("This build", value: updates.current)
                    if let build = updates.available {
                        LabeledContent("On the shelf", value: build.build)
                        Button("Install \(build.build)", systemImage: "arrow.down.app") {
                            Task { await updates.install(openURL) }
                        }
                    } else if updates.signedInAs != nil {
                        Text(updates.checking ? "Checking…" : "Agents is up to date.").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("New builds come from GitKittie Shelf, dev channel. Agents checks when it comes to the front, at most every 15 minutes.")
                }
                if let name = updates.signedInAs {
                    Section("Shelf") {
                        LabeledContent("Signed in as", value: name)
                        if let server = updates.server { LabeledContent("Server", value: server.host ?? server.absoluteString) }
                        Button("Check Now", systemImage: "arrow.clockwise") { Task { await updates.check(force: true) } }
                            .disabled(updates.checking)
                        Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            Task { working = true; await updates.signOut(); working = false }
                        }
                        .disabled(working)
                    }
                } else {
                    Section {
                        TextField("https://shelf…/login/shelf_link_…", text: $link)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        HStack {
                            PasteButton(payloadType: String.self) { strings in
                                if let first = strings.first { link = first }
                            }
                            Spacer()
                            Button("Sign In") {
                                Task { working = true; await updates.signIn(with: link); working = false }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(link.isEmpty || working)
                        }
                    } header: {
                        Text("Sign In to the Shelf")
                    } footer: {
                        Text("Make a login link on the shelf (Devices, Invite) or with `shelf login-link --name \"Agents iPhone\"`, and paste it here. A link works once.")
                    }
                }
                if let problem = updates.problem {
                    Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
            .mobileTerminalForm()
            .navigationTitle("Updates")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
#endif
