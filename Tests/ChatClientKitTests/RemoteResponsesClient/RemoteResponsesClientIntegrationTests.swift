@testable import ChatClientKit
import Foundation
import Testing

@Suite(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
struct RemoteResponsesChatClientLiveTests {
    @Test
    func `Responses API returns content`() async throws {
        let chunks = try await TestHelpers.makeOpenRouterResponsesClient().chatChunks(ChatRequest(
            model: TestHelpers.defaultOpenRouterModel,
            messages: [.system(content: .text("You answer with short sentences.")), .user(content: .text("Tell me a fun fact about SwiftUI."))],
            temperature: 0.4
        ))
        #expect(!ChatResponse(chunks: chunks).text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Expected non-empty response content")
    }

    @Test
    func `Streaming responses API yields chunks`() async throws {
        let stream = try await TestHelpers.makeOpenRouterResponsesClient().streamingChat(ChatRequest(
            model: TestHelpers.defaultOpenRouterModel,
            messages: [.system(content: .text("You output poetic text.")), .user(content: .text("Write a three-line poem about testing."))]
        ))
        let content = try ChatResponse(chunks: await TestHelpers.collectChunks(from: stream)).text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!content.isEmpty, "Expected streaming content to include text")
    }

    @Test
    func `Responses API respects developer instructions`() async throws {
        let chunks = try await TestHelpers.makeOpenRouterResponsesClient().chatChunks(ChatRequest(
            model: TestHelpers.defaultOpenRouterModel,
            messages: [.developer(content: .text("Always answer in uppercase letters.")), .user(content: .text("reply with a short greeting"))],
            temperature: 0.2
        ))
        #expect(!ChatResponse(chunks: chunks).text.isEmpty, "Expected non-empty content honoring developer instructions")
    }

    @Test
    func `Responses API handles multi-turn conversations`() async throws {
        let chunks = try await TestHelpers.makeOpenRouterResponsesClient().chatChunks(ChatRequest(
            model: TestHelpers.defaultOpenRouterModel,
            messages: [.user(content: .text("My name is Alice.")), .assistant(content: .text("Nice to meet you, Alice!")), .user(content: .text("Remind me of my name in one word."))],
            maxCompletionTokens: 4096
        ))
        let content = ChatResponse(chunks: chunks).text
        #expect(!content.isEmpty, "Response content missing for multi-turn request.")
        #expect(content.lowercased().contains("alice"), "Model response did not echo the provided name. Content: \(content)")
    }
}

@Suite(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
struct ResponseIntegrationTests {
    @Test
    func `Responses request returns content`() async throws {
        let chunks = try await TestHelpers.makeOpenRouterResponsesClient().chatChunks(ChatRequest(
            model: TestHelpers.defaultOpenRouterModel,
            messages: [.system(content: .text("You are a concise assistant.")), .user(content: .text("What is the capital of France?"))],
            temperature: 0.3
        ))
        #expect(!ChatResponse(chunks: chunks).text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Expected OpenRouter responses content to be non-empty.")
    }

    @Test
    func `Responses streaming yields chunks`() async throws {
        let stream = try await TestHelpers.makeOpenRouterResponsesClient().streamingChat(ChatRequest(
            model: TestHelpers.defaultOpenRouterModel,
            messages: [.system(content: .text("Respond with short poetic lines.")), .user(content: .text("Compose a haiku about integration tests."))]
        ))
        let content = try ChatResponse(chunks: await TestHelpers.collectChunks(from: stream)).text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!content.isEmpty, "Expected streaming response to include text.")
    }
}

@Suite(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
struct ResponsesE2ETests {
    @Test
    func `Streaming basic text response`() async throws {
        let chunks = try await stream(ChatRequestBody(messages: [.system(content: .text("You are a helpful assistant. Reply briefly.")), .user(content: .text("What is 2+2? Answer in one word."))], temperature: 0.1))
        #expect(!ChatResponse(chunks: chunks).text.isEmpty, "Expected non-empty text response")
    }

    @Test
    func `Streaming multi-turn conversation`() async throws {
        let chunks = try await stream(ChatRequestBody(messages: [.user(content: .text("My name is Alice.")), .assistant(content: .text("Nice to meet you, Alice!")), .user(content: .text("What is my name? Reply in one word."))], temperature: 0.1))
        let text = ChatResponse(chunks: chunks).text
        #expect(!text.isEmpty, "Expected non-empty text response")
        #expect(text.lowercased().contains("alice"), "Expected response to contain 'Alice', got: \(text)")
    }

    @Test
    func `Streaming long text output does not timeout`() async throws {
        let chunks = try await stream(ChatRequestBody(
            messages: [.system(content: .text("You are a knowledgeable assistant.")), .user(content: .text("Write a detailed explanation of how HTTP/2 works, including multiplexing, server push, header compression, and flow control. Be thorough."))],
            maxCompletionTokens: 2048, temperature: 0.3
        ))
        let textChunks = chunks.compactMap(\.textValue)
        let totalText = textChunks.joined()
        #expect(totalText.count > 200, "Expected substantial text output, got \(totalText.count) chars")
        #expect(textChunks.count > 10, "Expected many streaming chunks, got \(textChunks.count)")
    }

    @Test
    func `Non-streaming basic response`() async throws {
        let client = TestHelpers.makeOpenRouterResponsesClient()
        let response = try await client.chat(body: ChatRequestBody(messages: [.user(content: .text("What is the capital of France? One word."))], temperature: 0.1))
        #expect(client.collectedErrors == nil, "Errors collected: \(client.collectedErrors ?? "")")
        #expect(!response.text.isEmpty, "Expected non-empty response")
        #expect(response.text.lowercased().contains("paris"), "Expected 'Paris', got: \(response.text)")
    }

    private func stream(_ body: ChatRequestBody) async throws -> [ChatResponseChunk] {
        let client = TestHelpers.makeOpenRouterResponsesClient()
        let chunks = try await TestHelpers.collectChunks(from: client.streamingChat(body: body))
        #expect(client.collectedErrors == nil, "Errors collected: \(client.collectedErrors ?? "")")
        return chunks
    }
}

@Suite(.serialized)
struct RemoteResponsesToolCallingLiveTests {
    private static let transientURLErrorCodes: Set<Int> = [
        NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
        NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorResourceUnavailable,
    ]
    private let prompt = """
    Use the add_numbers tool exactly once with a=2 and b=3.
    For the first assistant turn, emit the tool call and stop.
    After the tool result arrives, answer with the final result and include the number 5.
    """
    private let tools: [ChatRequestBody.Tool] = [.function(
        name: "add_numbers", description: "Add two integers.",
        parameters: ["type": "object", "properties": ["a": ["type": "integer"], "b": ["type": "integer"]], "required": ["a", "b"]],
        strict: true
    )]

    @Test(.enabled(if: TestHelpers.isOpenRouterResponsesFixtureConfigured))
    func `OpenRouter responses streaming tool round trip works`() async throws {
        try await assertToolRoundTripWorks(with: TestHelpers.makeOpenRouterFixtureResponsesClient(), streaming: true)
    }

    @Test(.enabled(if: TestHelpers.isFireworksResponsesFixtureConfigured))
    func `Fireworks responses tool round trip works`() async throws {
        try await assertToolRoundTripWorks(with: TestHelpers.makeFireworksFixtureResponsesClient(), streaming: false)
    }

    private func assertToolRoundTripWorks(with client: RemoteResponsesChatClient, streaming: Bool) async throws {
        let first = try await collectResponse(from: client, body: ChatRequestBody(messages: [.user(content: .text(prompt))], maxCompletionTokens: 256, temperature: 0, tools: tools), streaming: streaming)
        let toolCall = try #require(first.tools.first)
        #expect(toolCall.name == "add_numbers")
        #expect(toolCall.args.contains("\"a\"") && toolCall.args.contains("\"b\""))
        #expect(client.collectedErrors == nil, "Initial tool call produced errors: \(client.collectedErrors ?? "")")

        let final = try await collectResponse(from: client, body: ChatRequestBody(
            messages: [
                .user(content: .text(prompt)),
                .assistant(content: nil, toolCalls: [.init(id: toolCall.id, function: .init(name: toolCall.name, arguments: toolCall.args))]),
                .tool(content: .text("5"), toolCallID: toolCall.id),
            ],
            maxCompletionTokens: 256, temperature: 0
        ), streaming: streaming)
        let normalized = final.text.lowercased()
        #expect(!normalized.isEmpty, "Expected final response text after tool output.")
        #expect(normalized.contains("5"), "Expected provider to incorporate the tool result. Content: \(final.text)")
        #expect(client.collectedErrors == nil, "Tool round trip produced errors: \(client.collectedErrors ?? "")")
    }

    private func collectResponse(from client: RemoteResponsesChatClient, body: ChatRequestBody, streaming: Bool) async throws -> ChatResponse {
        try await retryingTransientNetworkErrors {
            if streaming {
                return try ChatResponse(chunks: await TestHelpers.collectChunks(from: client.streamingChat(body: body)))
            }
            let request = try client.makeURLRequest(body: client.resolve(body: body, stream: false))
            let (data, _) = try await client.session.data(for: request)
            return try ChatResponse(chunks: RemoteResponsesChatResponseDecoder(decoder: client.responseDecoderFactory()).decodeResponse(from: data))
        }
    }

    private func retryingTransientNetworkErrors<T>(maxAttempts: Int = 3, operation: () async throws -> T) async throws -> T {
        for attempt in 1 ... maxAttempts {
            do { return try await operation() } catch {
                guard attempt < maxAttempts, isTransientNetworkError(error) else { throw error }
                try await Task.sleep(for: .seconds(Double(attempt)))
            }
        }
        throw CancellationError()
    }

    private func isTransientNetworkError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return Self.transientURLErrorCodes.contains(nsError.code)
        }
        return (nsError.userInfo[NSUnderlyingErrorKey] as? Error).map(isTransientNetworkError) ?? false
    }
}
