import Foundation

struct CodexAllowance: Decodable {
    struct Window: Decodable {
        let usedPercent: Int
        let windowDurationMins: Int?
        let resetsAt: TimeInterval?
    }

    let primary: Window?
    let secondary: Window?
    let planType: String?
    var windows: [Window] { [primary, secondary].compactMap { $0 } }
}

@MainActor
final class CodexAllowanceRequest {
    private struct Response: Decodable {
        struct Limits: Decodable { let rateLimits: CodexAllowance }
        let id: Int?
        let result: Limits?
    }

    private var line = Data()
    private var discardLine = false
    private var requestedLimits = false
    private(set) var finished = false
    private(set) var allowance: CodexAllowance?

    func receive(_ data: Data, send: (Data) -> Void) {
        for byte in data where !finished {
            if byte == 10 {
                if !discardLine { inspect(send: send) }
                line.removeAll(keepingCapacity: true)
                discardLine = false
            } else if line.count < 65536 && !discardLine {
                line.append(byte)
            } else {
                discardLine = true
            }
        }
    }

    private func inspect(send: (Data) -> Void) {
        guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        if event["id"] as? Int == 1, !requestedLimits {
            guard event["result"] != nil else { finished = true; return }
            requestedLimits = true
            send(Data("{\"method\":\"initialized\"}\n{\"id\":2,\"method\":\"account/rateLimits/read\"}\n".utf8))
        } else if event["id"] as? Int == 2 {
            allowance = (try? JSONDecoder().decode(Response.self, from: line))?.result?.rateLimits
            finished = true
        }
    }
}
