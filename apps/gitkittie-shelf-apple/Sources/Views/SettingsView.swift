import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var server = ""
    @State private var confirmingSignOut = false

    var body: some View {
        Form {
            Section {
                TextField("https://shelf.hakobs.com", text: $server)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .onSubmit { _ = model.changeServer(to: server) }
                Button("Use this server") { _ = model.changeServer(to: server) }
                    .disabled(server == model.serverURL.absoluteString)
            } header: { Text("Server") } footer: {
                Text("A device token belongs to one server. Changing the address signs this device out.")
            }

            Section("This device") {
                LabeledContent("Name", value: model.session?.name ?? "")
                LabeledContent("Platform", value: Formatting.platformName(model.session?.platform))
                LabeledContent("Rights", value: model.canManage ? "Can manage the shelf" : "Read only")
            }

            if model.canManage {
                Section {
                    ForEach(model.retention) { setting in RetentionRow(setting: setting) }
                    if model.retention.isEmpty { Text("No apps yet.").foregroundStyle(.secondary) }
                } header: { Text("Retention") } footer: {
                    Text("Newest builds kept per platform for each app and channel; older ones are deleted when a new build is pushed. The newest build is never deleted. Default: \(model.defaultKeep).")
                }
            }

            if let message = model.errors[.settings] { Section { InlineError(message: message) } }

            Section {
                Button("Sign out", role: .destructive) { confirmingSignOut = true }
            } footer: {
                Text("Revokes this device's token on the server and removes it from the Keychain.")
            }
        }
        .formStyle(.grouped)
        .themedList()
        .navigationTitle("Settings")
        .refreshable { await model.refreshSettings() }
        .refreshToolbar(loading: model.loading.contains(.settings)) { await model.refreshSettings() }
        .task {
            server = model.serverURL.absoluteString
            await model.refreshSettings()
        }
        .confirmationDialog("Sign out of Shelf?", isPresented: $confirmingSignOut) {
            Button("Sign out", role: .destructive) { Task { await model.signOut() } }
        }
    }
}

private struct RetentionRow: View {
    let setting: RetentionSetting
    @Environment(AppModel.self) private var model

    var body: some View {
        Stepper(value: Binding(get: { setting.keep }, set: { value in Task { await model.setRetention(app: setting.app, channel: setting.channel, keep: value) } }), in: 1...100) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(setting.app) · \(setting.channel)")
                HStack(spacing: 8) {
                    Text("Keep \(setting.keep)\(setting.custom ? "" : " (default)")").font(.subheadline).foregroundStyle(.secondary)
                    if setting.custom {
                        Button("Use default") { Task { await model.setRetention(app: setting.app, channel: setting.channel, keep: nil) } }
                            .buttonStyle(.borderless).font(.subheadline)
                    }
                }
            }
        }
    }
}
