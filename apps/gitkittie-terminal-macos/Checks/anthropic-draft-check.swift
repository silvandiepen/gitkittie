// Run: swiftc Checks/anthropic-draft-check.swift Sources/TerminalAnthropicDraft.swift -o /tmp/anthropic-draft-check && /tmp/anthropic-draft-check
// The project has no test target; this checks the request body and the response reading without calling the API.
import Foundation
func check(_ c: Bool, _ m: String) { if !c { print("FAIL: \(m)"); exit(1) } else { print("ok: \(m)") } }
func json(_ d: Data) -> [String: Any] { try! JSONSerialization.jsonObject(with: d) as! [String: Any] }

let turns = [TerminalDraftTurn(role: "assistant", text: "Shall I delete the folder?"), TerminalDraftTurn(role: "user", text: "wait")]
let p = TerminalAnthropicDraft.prompt(turns: turns, waitingFor: "Agent has a question")
check(p.contains("Agent: Shall I delete") && p.contains("Person: wait") && p.contains("waiting for"), "prompt")

for model in TerminalDraftModel.allCases {
    let r = try! TerminalAnthropicDraft.request(key: "sk-ant-abcdefghijklmnopqrstuvwxyz", prompt: p, model: model)
    let b = json(r.httpBody!)
    check(b["model"] as? String == model.rawValue, "model id \(model.rawValue)")
    check(r.url!.absoluteString == "https://api.anthropic.com/v1/messages" && r.httpMethod == "POST", "url")
    check(r.value(forHTTPHeaderField: "x-api-key") == "sk-ant-abcdefghijklmnopqrstuvwxyz" && r.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01" && r.value(forHTTPHeaderField: "content-type") == "application/json", "headers")
    check((model.hasFallback) == (b["fallbacks"] as? String == "default"), "fallbacks only when supported")
    check((model.hasFallback) == (r.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01"), "beta header only when supported")
    for banned in ["temperature", "top_p", "top_k", "thinking", "tool_choice", "budget_tokens"] { check(b[banned] == nil, "no \(banned)") }
    check((b["output_config"] as? [String: String])?["effort"] == "low" && b["max_tokens"] as? Int == 1024, "effort and max_tokens")
    let msgs = b["messages"] as! [[String: String]]
    check(msgs.count == 1 && msgs[0]["role"] == "user", "single user message, no prefill")
    check(r.timeoutInterval == 45, "timeout")
}

func ok(_ s: String, _ m: TerminalDraftModel = .sonnet) throws -> TerminalDraftResult { try TerminalAnthropicDraft.parse(s.data(using: .utf8)!, status: 200, model: m) }
let good = try! ok(#"{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":"hm"},{"type":"fallback","x":1},{"type":"text","text":"  \"No, keep it.\" "}],"usage":{"input_tokens":1000000,"output_tokens":100000}}"#)
check(good.text == "No, keep it." && !good.cutOff, "text block only, quotes stripped")
check(abs(good.cost - 3.0) < 1e-9, "sonnet cost 2 + 1")
let h = try! ok(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"x"}],"usage":{"input_tokens":1000000,"output_tokens":1000000}}"#, .haiku)
check(abs(h.cost - 0.6) < 1e-9, "haiku cost")
let o = try! ok(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"x"}],"usage":{"input_tokens":1000000,"output_tokens":1000000}}"#, .opus)
check(abs(o.cost - 24) < 1e-9, "opus cost")
check(try! ok(#"{"stop_reason":"max_tokens","content":[{"type":"text","text":"abc"}],"usage":{}}"#).cutOff, "max_tokens marked cut off")
func fails(_ f: () throws -> Any, _ e: TerminalAIDraftError, _ m: String) { do { _ = try f(); check(false, m) } catch { check((error as? TerminalAIDraftError) == e, m) } }
fails({ try ok(#"{"stop_reason":"refusal","content":[{"type":"text","text":"no"}]}"#) }, .refused, "refusal")
fails({ try ok(#"{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":"x"}]}"#) }, .empty, "no text")
fails({ try TerminalAnthropicDraft.parse(Data(), status: 401, model: .sonnet) }, .rejectedKey, "401")
fails({ try TerminalAnthropicDraft.parse(Data(), status: 429, retryAfter: "12", model: .sonnet) }, .rateLimited(retryAfter: 12), "429")
fails({ try TerminalAnthropicDraft.parse(Data(), status: 503, model: .sonnet) }, .server(503), "5xx")
fails({ try TerminalAnthropicDraft.parse(#"{"error":{"type":"invalid_request_error","message":"bad field"}}"#.data(using: .utf8)!, status: 400, model: .sonnet) }, .api("bad field"), "400 message")
print("all passed")
