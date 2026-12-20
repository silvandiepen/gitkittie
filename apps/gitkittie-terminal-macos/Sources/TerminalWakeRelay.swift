import SwiftUI

enum TerminalWakeRelay {
    private struct Receipt: Decodable { let status: String }

    static func endpoint(_ value: String) throws -> URL {
        let path = #"/v1/hosts/[a-z0-9][a-z0-9-]{0,62}/wake"#
        guard let parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", parts.host?.lowercased().hasSuffix(".ts.net") == true,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.range(of: "^" + path + "$", options: .regularExpression) != nil,
              let url = parts.url else {
            throw TerminalHostError.detail("Enter the private Tailscale wake URL for this host.")
        }
        return url
    }

    static func send(to url: URL) async throws {
        let endpoint = try endpoint(url.absoluteString)
        let relay = try TerminalHost(name: "Wake Relay", address: endpoint.absoluteString)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        let receipt: Receipt = try await TerminalHTTP.fetch(request, on: relay, expectedStatus: 202)
        guard receipt.status == "requested" else {
            throw TerminalHostError.detail("The relay didn’t confirm the wake request.")
        }
    }
}

struct TerminalWakeRelaySettings: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let save: (URL?) throws -> Void
    @State private var address: String
    @State private var issue: String?

    init(host: TerminalHost, save: @escaping (URL?) throws -> Void) {
        self.host = host
        self.save = save
        _address = State(initialValue: host.wakeRelayURL?.absoluteString ?? "")
    }

    var body: some View {
        TerminalSheet(title: "Wake Relay") {
            Form {
                Group {
                    LabeledContent("Host", value: host.name)
                    TextField("Wake URL", text: $address)
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    #endif
                    Text("Paste the host’s wake link from your Raspberry Pi. Clear the link to turn wake off.")
                        .foregroundStyle(.secondary)
                    if let issue { Text(issue).foregroundStyle(.orange) }
                }.mobileTerminalRows()
            }
            .formStyle(.grouped)
        } secondary: {
            Button("Cancel") { dismiss() }
        } primary: {
            Button("Save") {
                do {
                    let cleaned = address.trimmingCharacters(in: .whitespacesAndNewlines)
                    try save(cleaned.isEmpty ? nil : TerminalWakeRelay.endpoint(cleaned))
                    dismiss()
                } catch { issue = error.localizedDescription }
            }
        }
        #if os(macOS)
        .frame(width: 470, height: 245)
        #endif
    }
}
