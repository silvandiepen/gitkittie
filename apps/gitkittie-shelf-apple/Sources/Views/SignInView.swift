import SwiftUI

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @State private var link = ""
    #if os(iOS)
    @State private var scanning = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: "books.vertical").font(.system(size: 40)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            Text("Shelf").font(.largeTitle.bold())
            Text("Paste a login link to sign this device in. Create one with `shelf login-link --name \"This device\"`, or Invite device in Shelf on another device.")
                .foregroundStyle(.secondary)
            TextField("https://shelf.hakobs.com/login/…", text: $link)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .onSubmit(submit)
            HStack(spacing: 12) {
                Button("Paste") { if let text = Clipboard.paste() { link = text } }
                Button(action: submit) {
                    if model.loading.contains(.signIn) { ProgressView().controlSize(.small) } else { Text("Sign in") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty || model.loading.contains(.signIn))
                #if os(iOS)
                Button { scanning = true } label: { Label("Scan QR code", systemImage: "qrcode.viewfinder") }
                #endif
            }
            InlineError(message: model.errors[.signIn])
            Text("Server: \(model.serverURL.absoluteString). A link from another server switches to it.")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: 520, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            QRScannerSheet { code in
                scanning = false
                link = code
                submit()
            }
        }
        #endif
    }

    private func submit() {
        let text = link
        Task { await model.signIn(with: text) }
    }
}
