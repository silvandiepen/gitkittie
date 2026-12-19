import SwiftUI

struct PushTokensView: View {
    @Environment(AppModel.self) private var model
    @State private var creating = false
    @State private var revoking: ShelfToken?

    var body: some View {
        Group {
            if model.canManage { list } else { ManageRequired() }
        }
        .navigationTitle("Push tokens")
    }

    private var list: some View {
        List {
            if let message = model.errors[.tokens] { InlineError(message: message).themedRows() }
            if model.tokens.isEmpty && !model.loading.contains(.tokens) && model.errors[.tokens] == nil {
                Text("No push tokens.").foregroundStyle(.secondary).themedRows()
            }
            ForEach(model.tokens) { token in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(token.name).font(.headline)
                            if token.current { Text("In use here").font(.caption).foregroundStyle(.secondary) }
                        }
                        Text(token.lastUsed.map { "last used \(Formatting.age($0))" } ?? "never used").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !token.current {
                        Button("Revoke", role: .destructive) { revoking = token }.accessibilityLabel("Revoke \(token.name)")
                    }
                }
                .themedRows()
            }
        }
        .themedList()
        .refreshable { await model.refreshTokens() }
        .refreshToolbar(loading: model.loading.contains(.tokens)) { await model.refreshTokens() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button { creating = true } label: { Label("New token", systemImage: "plus") } }
        }
        .task { await model.refreshTokens() }
        .sheet(isPresented: $creating) { NewTokenSheet() }
        .confirmationDialog("Revoke \(revoking?.name ?? "token")?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), presenting: revoking) { token in
            Button("Revoke", role: .destructive) { Task { await model.revokeToken(token) } }
        } message: { _ in
            Text("Anything using this token, such as the shelf CLI, stops working.")
        }
    }
}

struct NewTokenSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var created: NewPushToken?

    var body: some View {
        NavigationStack {
            Form {
                if let created {
                    Section {
                        Text(created.token).font(.footnote.monospaced()).textSelection(.enabled)
                        Button("Copy token") { Clipboard.copy(created.token) }
                    } header: {
                        Text("Token for \(created.name)")
                    } footer: {
                        Text("This is the only time the token is shown. Store it now, for example in the Keychain or SHELF_TOKEN.")
                    }
                } else {
                    Section {
                        TextField("Name, for example CI", text: $name)
                    } footer: {
                        Text("A push token can upload and delete builds and manage the shelf.")
                    }
                    if let message = model.errors[.tokens] { InlineError(message: message) }
                }
            }
            .formStyle(.grouped)
            .themedList()
            .navigationTitle("New push token")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(created == nil ? "Cancel" : "Done") { dismiss() } }
                if created == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") { Task { created = await model.createPushToken(name: name.trimmingCharacters(in: .whitespaces)) } }
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || model.loading.contains(.tokens))
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 280)
        #endif
    }
}
