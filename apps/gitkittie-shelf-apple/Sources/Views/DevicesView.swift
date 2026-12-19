import SwiftUI

struct DevicesView: View {
    @Environment(AppModel.self) private var model
    @State private var inviting = false
    @State private var revoking: ShelfDevice?

    var body: some View {
        Group {
            if model.canManage { list } else { ManageRequired() }
        }
        .navigationTitle("Devices")
    }

    private var list: some View {
        List {
            if let message = model.errors[.devices] { InlineError(message: message).themedRows() }
            ForEach(model.devices) { device in
                HStack(spacing: 12) {
                    Image(systemName: Formatting.platformSymbol(device.platform)).frame(width: 28).foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(device.name).font(.headline)
                            if device.current { Text("This device").font(.caption).foregroundStyle(.secondary) }
                            if device.manage { Text("Can manage").font(.caption).foregroundStyle(Theme.accentText) }
                        }
                        Text("\(Formatting.platformName(device.platform)) · \(lastUsed(device))").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !device.current {
                        Button("Revoke", role: .destructive) { revoking = device }
                            .accessibilityLabel("Revoke \(device.name)")
                    }
                }
                .themedRows()
                .swipeActions { if !device.current { Button("Revoke", role: .destructive) { revoking = device } } }
            }
        }
        .themedList()
        .refreshable { await model.refreshDevices() }
        .refreshToolbar(loading: model.loading.contains(.devices)) { await model.refreshDevices() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { inviting = true } label: { Label("Add device", systemImage: "plus") }
            }
        }
        .task { await model.refreshDevices() }
        .sheet(isPresented: $inviting) { InviteDeviceSheet() }
        .confirmationDialog("Revoke \(revoking?.name ?? "device")?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), presenting: revoking) { device in
            Button("Revoke", role: .destructive) { Task { await model.revokeDevice(device) } }
        } message: { _ in
            Text("It is signed out at once and needs a new invitation.")
        }
    }

    @MainActor private func lastUsed(_ device: ShelfDevice) -> String {
        device.lastUsed.map { "last used \(Formatting.age($0))" } ?? "never used"
    }
}

struct InviteDeviceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var lifetime = InviteLifetime.hour
    @State private var manage = false
    @State private var invite: InviteResponse?

    var body: some View {
        NavigationStack {
            Form {
                if let invite {
                    Section("Invitation for \(invite.name)") {
                        VStack(spacing: 12) {
                            QRCodeView(text: invite.url.absoluteString, size: 220)
                            Text("Works once\(invite.manage ? ", and the device may manage the shelf" : ""). Valid until \(invite.expires.formatted(date: .abbreviated, time: .shortened)).")
                                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        Text(invite.url.absoluteString).font(.footnote.monospaced()).textSelection(.enabled)
                        Button("Copy link") { Clipboard.copy(invite.url.absoluteString) }
                        ShareLink(item: invite.url) { Label("Share link", systemImage: "square.and.arrow.up") }
                    }
                } else {
                    Section {
                        TextField("Name, for example iPhone 18", text: $name)
                        Picker("Valid for", selection: $lifetime) {
                            ForEach(InviteLifetime.allCases) { Text($0.label).tag($0) }
                        }
                        Toggle("May manage the shelf", isOn: $manage)
                    } footer: {
                        Text("The link signs in one device and then stops working.")
                    }
                    if let message = model.errors[.devices] { InlineError(message: message) }
                }
            }
            .formStyle(.grouped)
            .themedList()
            .navigationTitle("Add device")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(invite == nil ? "Cancel" : "Done") { dismiss() } }
                if invite == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") {
                            Task { invite = await model.invite(name: name.trimmingCharacters(in: .whitespaces), lifetime: lifetime, manage: manage) }
                        }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || model.loading.contains(.devices))
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 460)
        #endif
    }
}
