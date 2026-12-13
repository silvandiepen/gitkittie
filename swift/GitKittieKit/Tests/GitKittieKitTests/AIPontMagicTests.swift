import XCTest
@testable import GitKittieKit

final class AIPontMagicTests: XCTestCase {
    func testEnhanceWritingSendsOnlyTheDraftAsUserContent() async throws {
        let transport = MockAIPontTransport(body: #"{"choices":[{"message":{"content":"Make the background darker."}}]}"#)
        let service = AIPontMagicService(transport: transport)
        let draft = "make bg kinda darker"
        let result = try await service.enhanceWriting(
            draft, configuration: AIPontMagicConfiguration(provider: .openAICompatible, apiKey: "test-key", model: "test-model")
        )

        XCTAssertEqual(result, "Make the background darker.")
        let body = try XCTUnwrap(transport.lastRequest?.httpBody)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(payload["messages"] as? [[String: String]])
        XCTAssertEqual(messages.last, ["role": "user", "content": draft])
        XCTAssertTrue(messages.first?["content"]?.contains("Preserve its intent") == true)
    }

    func testReviewEnhanceKeepsAnImageChangeAsFeedback() async throws {
        let original = "Make the image square, which would be good use for a visual."
        let transport = MockAIPontTransport(body: #"{"choices":[{"message":{"content":"Please make the image square so it can be used as a visual."}}]}"#)
        let service = AIPontMagicService(transport: transport)
        let result = try await service.enhanceWriting(original, configuration: writingConfiguration, context: .reviewFeedback)
        XCTAssertEqual(result, "Please make the image square so it can be used as a visual.")

        let body = try XCTUnwrap(transport.lastRequest?.httpBody)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(payload["messages"] as? [[String: String]])
        XCTAssertEqual(messages.last, ["role": "user", "content": original])
        let instructions = try XCTUnwrap(messages.first?["content"])
        XCTAssertTrue(instructions.contains("keep the change as a request"))
        XCTAssertTrue(instructions.contains("invent text to place on the image"))
    }

    func testReviewEnhanceRejectsInventedLinksAndImagePlaceholders() async {
        let responses = [
            #"{"choices":[{"message":{"content":"[Image: Square layout with the text \"Good Use\" centered, including the link: [https://example.com]]"}}]}"#,
            #"{"choices":[{"message":{"content":"[Image: A square crop]"}}]}"#,
            #"{"choices":[{"message":{"content":"Please make the visual square. See [example](https://example.com)."}}]}"#
        ]
        for response in responses {
            let service = AIPontMagicService(transport: MockAIPontTransport(body: response))
            do {
                _ = try await service.enhanceWriting("Make the image square.", configuration: writingConfiguration, context: .reviewFeedback)
                XCTFail("Expected the rewrite to be rejected")
            } catch AIPontMagicError.unusableRewrite {
            } catch {
                XCTFail("Expected unusableRewrite, got \(error)")
            }
        }
    }

    func testReviewEnhanceAllowsAnExistingLink() async throws {
        let transport = MockAIPontTransport(body: #"{"choices":[{"message":{"content":"Please match the [reference](https://example.com/design)."}}]}"#)
        let service = AIPontMagicService(transport: transport)
        let result = try await service.enhanceWriting("match https://example.com/design",
                                                      configuration: writingConfiguration, context: .reviewFeedback)
        XCTAssertEqual(result, "Please match the [reference](https://example.com/design).")
    }

    private var writingConfiguration: AIPontMagicConfiguration {
        AIPontMagicConfiguration(provider: .openAICompatible, apiKey: "test-key", model: "test-model")
    }

    func testOpenAICompatibleMagicRequestParsesCommitMessage() async throws {
        let transport = MockAIPontTransport(body: #"{"choices":[{"message":{"content":"feat: explain history rewrite\n\nMake rebasing clearer."}}]}"#)
        let service = AIPontMagicService(transport: transport)

        let draft = try await service.draftCommitMessage(
            configuration: AIPontMagicConfiguration(
                provider: .openAICompatible,
                apiKey: "test-key",
                model: "gpt-test",
                endpoint: URL(string: "https://example.com/v1/chat/completions")
            ),
            request: AIPontMagicRequest(subject: "rough", body: "", diff: "+new line")
        )

        XCTAssertEqual(draft, "feat: explain history rewrite\n\nMake rebasing clearer.")
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertEqual(request.url?.absoluteString, "https://example.com/v1/chat/completions")
        let body = try XCTUnwrap(request.httpBody)
        let text = String(data: body, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("gpt-test"))
        XCTAssertTrue(text.contains("+new line"))
    }

    func testAnthropicMagicRequestParsesCommitMessage() async throws {
        let transport = MockAIPontTransport(body: #"{"content":[{"type":"text","text":"fix: resolve conflict wording"}]}"#)
        let service = AIPontMagicService(transport: transport)

        let draft = try await service.draftCommitMessage(
            configuration: AIPontMagicConfiguration(
                provider: .anthropic,
                apiKey: "anthropic-key",
                model: "claude-test",
                endpoint: URL(string: "https://example.com/v1/messages")
            ),
            request: AIPontMagicRequest(subject: "rough", body: "body", diff: "-old\n+new")
        )

        XCTAssertEqual(draft, "fix: resolve conflict wording")
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "anthropic-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
    }

    func testGeminiMagicRequestUsesQueryKeyAndParsesCommitMessage() async throws {
        let transport = MockAIPontTransport(body: #"{"candidates":[{"content":{"parts":[{"text":"refactor: split commit flow"}]}}]}"#)
        let service = AIPontMagicService(transport: transport)

        let draft = try await service.draftCommitMessage(
            configuration: AIPontMagicConfiguration(
                provider: .gemini,
                apiKey: "gemini-key",
                model: "ignored-by-gemini-endpoint",
                endpoint: URL(string: "https://example.com/generateContent")
            ),
            request: AIPontMagicRequest(subject: "rough", body: "", diff: "+hunk")
        )

        XCTAssertEqual(draft, "refactor: split commit flow")
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.url?.query, "key=gemini-key")
    }

    func testMagicRequiresBYOKKey() async {
        let service = AIPontMagicService(transport: MockAIPontTransport(body: "{}"))

        do {
            _ = try await service.draftCommitMessage(
                configuration: AIPontMagicConfiguration(provider: .openAICompatible, apiKey: " ", model: "gpt-test"),
                request: AIPontMagicRequest(subject: "rough", body: "", diff: "+line")
            )
            XCTFail("Expected missing API key")
        } catch AIPontMagicError.missingAPIKey {
        } catch {
            XCTFail("Expected missing API key, got \(error)")
        }
    }
}

private final class MockAIPontTransport: AIPontHTTPTransport, @unchecked Sendable {
    private let body: String
    private let statusCode: Int
    private(set) var lastRequest: URLRequest?

    init(body: String, statusCode: Int = 200) {
        self.body = body
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (Data(body.utf8), response)
    }
}
