import SwiftUI

struct BuildsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if let message = model.errors[.builds] { InlineError(message: message).themedRows() }
            if model.apps.isEmpty && !model.loading.contains(.builds) && model.errors[.builds] == nil {
                Text("Nothing on the shelf yet. Push a build with `shelf push`.").foregroundStyle(.secondary).themedRows()
            }
            ForEach(model.apps) { app in
                NavigationLink(value: app) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name).font(.headline)
                        Text(app.latest.map { "\($0.channel) \($0.version) (\($0.build))" }.joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .themedRows()
            }
        }
        .themedList()
        .navigationTitle("Builds")
        .navigationDestination(for: ShelfAppEntry.self) { AppBuildsView(app: $0) }
        .refreshable { await model.refreshBuilds() }
        .refreshToolbar(loading: model.loading.contains(.builds)) { await model.refreshBuilds() }
        .task { if model.apps.isEmpty { await model.refreshBuilds() } }
    }
}

extension ShelfAppEntry: Hashable {
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct AppBuildsView: View {
    let app: ShelfAppEntry
    @Environment(AppModel.self) private var model
    @State private var channel: String

    init(app: ShelfAppEntry) {
        self.app = app
        _channel = State(initialValue: app.channels.first ?? "dev")
    }

    var body: some View {
        List {
            if app.channels.count > 1 {
                Picker("Channel", selection: $channel) {
                    ForEach(app.channels, id: \.self) { Text($0) }
                }
                .pickerStyle(.segmented)
                .themedRows()
            }
            if let message = model.errors[.builds] { InlineError(message: message).themedRows() }
            let builds = model.builds(app: app.id, channel: channel)
            if builds.isEmpty && !model.loading.contains(.builds) {
                Text("No \(channel) builds.").foregroundStyle(.secondary).themedRows()
            }
            ForEach(builds) { build in
                BuildRow(build: build, viewer: model.viewer).themedRows()
            }
        }
        .themedList()
        .navigationTitle(app.name)
        .refreshable { await model.loadBuilds(app: app.id, channel: channel) }
        .refreshToolbar(loading: model.loading.contains(.builds)) { await model.loadBuilds(app: app.id, channel: channel) }
        .task(id: channel) { await model.loadBuilds(app: app.id, channel: channel) }
    }
}

struct BuildRow: View {
    let build: ShelfBuild
    let viewer: ViewerPlatform
    @Environment(\.openURL) private var openURL
    @State private var showingQR = false

    private var availability: Availability { .of(build: build.buildPlatform, viewer: viewer) }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(build.version).font(.headline)
                    Text("(\(build.build))").foregroundStyle(.secondary)
                    Image(systemName: Formatting.platformSymbol(build.platform)).foregroundStyle(.secondary).accessibilityLabel(Formatting.platformName(build.platform))
                }
                Text(details).font(.subheadline).foregroundStyle(.secondary)
                if let note = availabilityNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            action
        }
        .opacity(availability == .unavailable ? 0.5 : 1)
        .accessibilityElement(children: .contain)
        #if os(macOS)
        .popover(isPresented: $showingQR) { qrPopover }
        #else
        .sheet(isPresented: $showingQR) { qrPopover.presentationDetents([.medium]) }
        #endif
    }

    @MainActor private var details: String {
        var parts: [String] = []
        if let branch = build.branch { parts.append(branch) }
        if let commit = build.commit { parts.append(String(commit.prefix(7))) }
        parts.append(Formatting.age(build.date))
        parts.append(Formatting.size(build.size))
        return parts.joined(separator: " · ")
    }

    private var availabilityNote: String? {
        switch availability {
        case .primary: nil
        case .secondary: "iPhone & iPad app. Not for this Mac."
        case .unavailable: "Mac only. Not available on this device."
        }
    }

    @ViewBuilder private var action: some View {
        switch availability {
        case .primary:
            if build.buildPlatform == .ios, let url = build.installUrl {
                Button("Install") { openURL(url) }.buttonStyle(.borderedProminent)
            } else if let url = build.downloadUrl {
                Button("Download") { openURL(url) }.buttonStyle(.borderedProminent)
            }
        case .secondary:
            VStack(alignment: .trailing, spacing: 6) {
                if build.installUrl != nil { Button("Install on iPhone") { showingQR = true } }
                if let url = build.downloadUrl { Button("Download .ipa") { openURL(url) }.buttonStyle(.borderless) }
            }
        case .unavailable:
            Text("Unavailable").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var qrPopover: some View {
        if let url = build.installUrl {
            VStack(spacing: 12) {
                Text("Scan with an iPhone or iPad").font(.headline)
                QRCodeView(text: url.absoluteString, size: 240)
                Text("Open the phone's camera and tap the link. It works for an hour.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(24)
        }
    }
}
