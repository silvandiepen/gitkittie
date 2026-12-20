import Foundation

@MainActor
final class ProofWorkspaceCheck {
    private let marker: String
    private let report: ((String) -> Void)?
    private let reportFiles: (([String]) -> Void)?
    private var line = Data()
    private(set) var turnCompleted = false
    private(set) var tokens: CodexTurnTokens?
    private(set) var commandVerified = false
    private(set) var failureSummary = ""
    private(set) var progress = "Waiting for Codex to start."

    init(marker: String, report: ((String) -> Void)? = nil, reportFiles: (([String]) -> Void)? = nil) {
        self.marker = marker
        self.report = report
        self.reportFiles = reportFiles
    }

    func receive(_ data: Data) {
        for byte in data {
            if byte == 10 {
                inspectLine()
                line.removeAll(keepingCapacity: true)
            } else if line.count < 65536 {
                line.append(byte)
            }
        }
    }

    private func inspectLine() {
        if let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
            switch event["type"] as? String {
            case "thread.started": progress = "Codex started its session."
            case "turn.started":
                progress = "Codex started its model turn."
                report?(progress)
            case "turn.completed":
                turnCompleted = true
                if let usage = event["usage"] as? [String: Any],
                   let input = usage["input_tokens"] as? Int,
                   let output = usage["output_tokens"] as? Int {
                    tokens = CodexTurnTokens(input: input, cachedInput: usage["cached_input_tokens"] as? Int ?? 0,
                                             output: output)
                }
                progress = "Codex completed its model turn."
            case "turn.failed":
                progress = "The model turn failed."
                let error = event["error"] as? [String: Any]
                classify(error?["message"] as? String ?? "")
            case "error":
                let error = event["error"] as? [String: Any]
                classify(error?["message"] as? String ?? event["message"] as? String ?? "")
            case "item.completed":
                guard let item = event["item"] as? [String: Any] else { return }
                if item["type"] as? String == "agent_message", let text = item["text"] as? String {
                    report?(text)
                }
                if item["type"] as? String == "file_change", let changes = item["changes"] as? [[String: Any]] {
                    let paths = changes.compactMap { $0["path"] as? String }
                    if !paths.isEmpty {
                        reportFiles?(paths)
                        report?("Updated SwiftUI workspace files:\n" + paths.joined(separator: "\n"))
                    }
                }
                guard
                      item["type"] as? String == "command_execution", let code = item["exit_code"] as? Int else { return }
                if code != 0 {
                    let output = item["aggregated_output"] as? String ?? ""
                    classify(output)
                    report?("Command exited with status \(code).\n" + String(output.suffix(1_000)))
                    return
                }
                commandVerified = commandVerified || (item["aggregated_output"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == marker
            default: break
            }
        } else {
            classify(String(decoding: line, as: UTF8.self))
        }
    }

    private func classify(_ text: String) {
        if text.localizedCaseInsensitiveContains("not logged in") || text.contains("401 Unauthorized") {
            failureSummary = " Account authorization is required."
        } else if text.localizedCaseInsensitiveContains("not a git repository") || text.contains("not inside a trusted directory") {
            failureSummary = " Codex rejected the sample repository."
        } else if text.localizedCaseInsensitiveContains("limit") && text.localizedCaseInsensitiveContains("usage") {
            failureSummary = " The account reported a usage limit."
        } else if text.localizedCaseInsensitiveContains("certificate") && text.localizedCaseInsensitiveContains("failed") {
            failureSummary = " The connection reported a certificate error."
        }
    }
}
