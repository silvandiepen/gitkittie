import Foundation

struct ProofDeviceCode {
    let url: URL
    let value: String
    let expires: Date
}

@MainActor
final class ProofDeviceSignInOutput {
    private var tail = Data()
    private static let expectedURL = URL(string: "https://auth.openai.com/codex/device")!
    private(set) var code: ProofDeviceCode?
    private(set) var certificateError = false

    func receive(_ data: Data) {
        tail.append(data)
        if tail.count > 8192 { tail = Data(tail.suffix(8192)) }
        let output = String(decoding: tail, as: UTF8.self)
            .replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)

        let certificateMessages = [
            "Cannot configure the bundled CA certificates",
            "Failed to read CA certificate file",
            "Failed to load CA certificates from",
        ]
        certificateError = certificateError || certificateMessages.contains { output.localizedCaseInsensitiveContains($0) }
        guard code == nil, !certificateError,
              let link = output.range(of: #"(?m)^\s*(https://[^\s]+)[ \t]*\r?$"#, options: .regularExpression),
              URL(string: output[link].trimmingCharacters(in: .whitespacesAndNewlines)) == Self.expectedURL,
              let instructions = output.range(of: "Enter this one-time code"), link.upperBound <= instructions.lowerBound,
              let match = output[instructions.upperBound...].range(
                of: #"\r?\n[ \t]+[A-Z0-9]{4,5}-[A-Z0-9]{4,5}[ \t]*\r?\n"#, options: .regularExpression
              ) else { return }

        let value = output[match].trimmingCharacters(in: .whitespacesAndNewlines)
        code = ProofDeviceCode(url: Self.expectedURL, value: value, expires: Date().addingTimeInterval(15 * 60))
        tail.removeAll()
    }
}
