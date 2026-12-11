@testable import ChatClientKit
import Foundation
@preconcurrency import MLXLMCommon
import os
import Testing

@Suite(.serialized)
struct MLXModelCoordinatorTests {
    @Test
    func `Default tokenizer loader resolves tokenizer from local fixture`() async throws {
        let directory = try #require(Bundle.module.url(forResource: "TokenizerOnlyModel", withExtension: nil, subdirectory: "Fixtures"))
        let tokenizer = try await DefaultMLXTokenizerLoader().load(from: directory)
        #expect(tokenizer.convertTokenToId("offline") == 4)
        #expect(tokenizer.decode(tokenIds: [4, 5], skipSpecialTokens: false) == "offline path")
    }

    @Test
    func `Coordinator caches containers for identical configuration and kind`() async throws {
        guard let (config, coordinator) = makeFixtureCoordinator() else { return }
        let first = try await coordinator.container(for: config, kind: .llm)
        let second = try await coordinator.container(for: config, kind: .llm)
        #expect(first === second)
    }

    @Test
    func `Coordinator reuses in-flight task for identical concurrent requests`() async throws {
        guard let (config, coordinator) = makeFixtureCoordinator() else { return }
        async let pendingFirst = coordinator.container(for: config, kind: .llm)
        async let pendingSecond = coordinator.container(for: config, kind: .llm)
        let containers = try await (pendingFirst, pendingSecond)
        #expect(containers.0 === containers.1)
    }

    @Test
    func `Reset clears cached container`() async throws {
        guard let (config, coordinator) = makeFixtureCoordinator() else { return }
        let first = try await coordinator.container(for: config, kind: .llm)
        await coordinator.reset()
        let second = try await coordinator.container(for: config, kind: .llm)
        #expect(first !== second)
    }

    private func makeFixtureCoordinator() -> (ModelConfiguration, MLXModelCoordinator)? {
        TestHelpers.fixtureURL(named: "mlx_testing_model").map { (ModelConfiguration(directory: $0), MLXModelCoordinator(tokenizerLoader: StubTokenizer())) }
    }
}

private struct StubTokenizer: Tokenizer, TokenizerLoader {
    var bosToken: String? {
        nil
    }

    var eosToken: String? {
        nil
    }

    var unknownToken: String? {
        nil
    }

    func load(from _: URL) async throws -> any Tokenizer {
        self
    }

    func encode(text _: String, addSpecialTokens _: Bool) -> [Int] {
        []
    }

    func decode(tokenIds _: [Int], skipSpecialTokens _: Bool) -> String {
        ""
    }

    func convertTokenToId(_: String) -> Int? {
        nil
    }

    func convertIdToToken(_: Int) -> String? {
        nil
    }

    func applyChatTemplate(messages _: [[String: any Sendable]], tools _: [[String: any Sendable]]?, additionalContext _: [String: any Sendable]?) throws -> [Int] {
        []
    }
}

@Suite(.serialized)
struct MLXChatClientQueueTests {
    private struct InferenceTiming: Sendable { let chunks: Int; let attempt: Date; let firstChunk: Date?; let completion: Date }

    @Test
    func `Queue blocks concurrent acquisitions until release`() async throws {
        let queue = MLXChatClientQueue.shared
        let acquired = OSAllocatedUnfairLock(initialState: false)
        let firstToken = queue.acquire()
        defer { queue.release(token: firstToken) }

        let secondTask = Task.detached(priority: .utility) {
            let token = queue.acquire()
            acquired.withLock { $0 = true }
            try? await Task.sleep(nanoseconds: 50_000_000)
            queue.release(token: token)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(acquired.withLock { $0 } == false)
        queue.release(token: firstToken)
        await secondTask.value
        #expect(acquired.withLock { $0 } == true)
    }

    @Test(.enabled(if: TestHelpers.isMLXModelAvailable))
    func `Queue allows only a single MLX inference at a time`() async throws {
        let modelURL = TestHelpers.fixtureURLOrSkip(named: "mlx_testing_model")
        let client = MLXChatClient(url: modelURL, preferredKind: .llm, coordinator: MLXModelCoordinator())
        var secondTask: Task<InferenceTiming, Error>?
        let first = try await runStreamingInference(prompt: "Respond with the word FIRST and nothing else.", client: client) {
            secondTask = Task(priority: .userInitiated) {
                try await runStreamingInference(prompt: "Respond with the word SECOND and nothing else.", client: client)
            }
        }
        let launchedSecondTask = try #require(secondTask)
        let second = try await launchedSecondTask.value
        #expect(first.chunks > 0)
        #expect(second.chunks > 0)
        let secondFirstChunk = try #require(second.firstChunk)
        #expect(second.attempt <= first.completion)
        #expect(secondFirstChunk.timeIntervalSince(first.completion) >= -0.05)
    }

    private func runStreamingInference(prompt: String, client: MLXChatClient, onFirstChunk: (() -> Void)? = nil) async throws -> InferenceTiming {
        let attempt = Date()
        let stream = try await client.streamingChat(body: ChatRequestBody(
            messages: [.system(content: .text("You are a concise testing assistant.")), .user(content: .text(prompt))],
            maxCompletionTokens: 64, stream: true, temperature: 0.0
        ))
        var chunks = 0
        var firstChunk: Date?
        for try await event in stream {
            guard case .text = event else { continue }
            chunks += 1
            if firstChunk == nil {
                firstChunk = Date(); onFirstChunk?()
            }
        }
        return InferenceTiming(chunks: chunks, attempt: attempt, firstChunk: firstChunk, completion: Date())
    }
}

/// Runs real inference against the `mlx_testing_model` fixture (`~/.testing/mlx_testing_model` or `<repo>/.test/mlx_testing_model`).
@Suite(.serialized)
struct MLXChatClientIntegrationTests {
    @Test(.enabled(if: TestHelpers.isMLXModelAvailable))
    func `Local MLX chat completion returns content`() async throws {
        let response = try await makeClient().chat(body: ChatRequestBody(
            messages: [.system(content: .text("Respond succinctly with HELLO.")), .user(content: .text("Say HELLO"))],
            maxCompletionTokens: 32, temperature: 0.0
        ))
        #expect(!response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test(.enabled(if: TestHelpers.isMLXModelAvailable))
    func `Local MLX stream ends when its consumer is cancelled`() async throws {
        let client = makeClient()
        let chunksBeforeCancel = 8
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let consumer = Task {
            defer { startedContinuation.finish() }
            let stream = try await client.streamingChat(body: ChatRequestBody(
                messages: [.user(content: .text("Count from 1 to 400, one number per line."))],
                maxCompletionTokens: 2048, temperature: 0.0
            ))
            var received = 0
            for try await chunk in stream {
                guard chunk.textValue != nil || chunk.reasoningValue != nil else { continue }
                received += 1
                if received == chunksBeforeCancel {
                    startedContinuation.yield()
                }
            }
            return received
        }

        for await _ in started {
            break
        }
        let cancelledAt = Date()
        consumer.cancel()
        let received = try await consumer.value
        let stopDelay = Date().timeIntervalSince(cancelledAt)
        #expect(received >= chunksBeforeCancel)
        #expect(received < 100)
        #expect(stopDelay < 5)

        // The cancelled stream must hand the MLX queue back, or this request waits forever.
        let followUp = try await client.chat(body: ChatRequestBody(messages: [.user(content: .text("Say HELLO"))], maxCompletionTokens: 32, temperature: 0.0))
        #expect(!followUp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test(.enabled(if: TestHelpers.isMLXModelAvailable))
    func `Local MLX tool call round trip parses the call and answers from its result`() async throws {
        let client = makeClient()
        let question = ChatRequestBody.Message.user(content: .text("What is the weather in Paris right now? Use the get_weather tool."))
        let call = try await client.chat(body: ChatRequestBody(messages: [question], maxCompletionTokens: 512, temperature: 0.0, tools: [TestHelpers.weatherTool]))
        let request = try #require(call.tools.first, "Expected a tool call, got text: \(call.text)")
        #expect(call.tools.count == 1)
        #expect(request.name == "get_weather")
        let arguments = try TestHelpers.jsonObject(from: Data(request.args.utf8))
        #expect((arguments["location"] as? String)?.localizedCaseInsensitiveContains("Paris") == true)
        expectNoToolProtocolText(in: call.text)

        let answer = try await client.chat(body: ChatRequestBody(
            messages: [
                question,
                .assistant(toolCalls: [.init(id: request.id, function: .init(name: request.name, arguments: request.args))]),
                .tool(content: .text(#"{"location":"Paris","condition":"sunny","temperature_celsius":21}"#), toolCallID: request.id),
            ],
            maxCompletionTokens: 512, temperature: 0.0, tools: [TestHelpers.weatherTool]
        ))
        let text = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(answer.tools.isEmpty)
        #expect(!text.isEmpty)
        #expect(text.localizedCaseInsensitiveContains("sunny") || text.contains("21"), "Expected the answer to use the tool result, got: \(text)")
        expectNoToolProtocolText(in: answer.text)
    }

    private func makeClient() -> MLXChatClient {
        MLXChatClient(url: TestHelpers.fixtureURLOrSkip(named: "mlx_testing_model"))
    }

    private func expectNoToolProtocolText(in text: String) {
        for marker in ["<tool_call>", "</tool_call>", "<function=", "<parameter="] {
            #expect(!text.contains(marker), "Tool-call markup leaked into the text: \(text)")
        }
    }
}
