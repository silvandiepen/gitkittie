import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @State private var selection: AppModel.Section? = .builds
    #endif

    var body: some View {
        Group {
            if model.isSignedIn {
                signedIn
            } else {
                SignInView()
            }
        }
        .background(Theme.window.ignoresSafeArea())
    }

    #if os(macOS)
    private var signedIn: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("Builds", systemImage: "shippingbox").tag(AppModel.Section.builds)
                Label("Devices", systemImage: "iphone.and.laptopcomputer").tag(AppModel.Section.devices)
                Label("Push tokens", systemImage: "key").tag(AppModel.Section.tokens)
                Label("Settings", systemImage: "gearshape").tag(AppModel.Section.settings)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .scrollContentBackground(.hidden)
            .background(Theme.sidebar)
        } detail: {
            NavigationStack {
                switch selection ?? .builds {
                case .devices: DevicesView()
                case .tokens: PushTokensView()
                case .settings: SettingsView()
                default: BuildsView()
                }
            }
        }
    }
    #else
    private var signedIn: some View {
        TabView {
            NavigationStack { BuildsView() }.tabItem { Label("Builds", systemImage: "shippingbox") }
            NavigationStack { DevicesView() }.tabItem { Label("Devices", systemImage: "iphone.and.laptopcomputer") }
            NavigationStack { PushTokensView() }.tabItem { Label("Push tokens", systemImage: "key") }
            NavigationStack { SettingsView() }.tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
    #endif
}

/// The inline error line every section shows above its content.
struct InlineError: View {
    let message: String?

    var body: some View {
        if let message {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
                .accessibilityLabel("Error: \(message)")
        }
    }
}

/// What a device without the manage flag sees where management lives.
struct ManageRequired: View {
    var body: some View {
        ContentUnavailableView(
            "This device cannot manage the shelf",
            systemImage: "lock",
            description: Text("Ask for an invitation with manage rights: shelf login-link --manage, or Invite device on a device that can manage.")
        )
    }
}

extension View {
    func refreshToolbar(loading: Bool, action: @escaping @MainActor () async -> Void) -> some View {
        toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await action() }
                } label: {
                    if loading { ProgressView().controlSize(.small) } else { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                .disabled(loading)
                .keyboardShortcut("r", modifiers: .command)
                .accessibilityLabel("Refresh")
            }
        }
    }
}
