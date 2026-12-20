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

    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private func waitUntil(timeoutNanoseconds: UInt64 = 5_000_000_000, condition: @Sendable () async -> Bool) async -> Bool {
        let start = ContinuousClock.now
        let deadline = Duration.nanoseconds(Int64(timeoutNanoseconds))
        while ContinuousClock.now - start < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }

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

    @Test
    func `Cancelling an active queued stream holds the queue until the worker finishes draining`() async throws {
        let queue = MLXChatClientQueue()
        let firstToken = try await queue.acquireAsync()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let drainGate = Gate()
        let firstChunkSent = Gate()
        let workerCancelled = Gate()

        let stream = MLXChatClient.makeQueuedStream(queue: queue, token: firstToken) { continuation in
            continuation.yield(.text("partial"))
            await firstChunkSent.open()

            // Wait until consumer cancels the stream, simulating in-flight Metal generation.
            let cancelledWait = Gate()
            await withTaskCancellationHandler {
                await cancelledWait.wait()
            } onCancel: {
                Task { await cancelledWait.open() }
            }

            events.withLock { $0.append("worker-cancelled") }
            await workerCancelled.open()
            // Simulate post-cancel MLX Metal executionStream.synchronize() drain.
            await drainGate.wait()
            events.withLock { $0.append("worker-drained") }
            continuation.finish()
        }

        let consumerReceivedChunk = Gate()
        let consumerFinished = OSAllocatedUnfairLock(initialState: false)
        let consumer = Task {
            for try await _ in stream {
                await consumerReceivedChunk.open()
            }
            consumerFinished.withLock { $0 = true }
        }

        await firstChunkSent.wait()
        await consumerReceivedChunk.wait()

        // Start a second waiter that wants the queue immediately.
        let secondAcquired = OSAllocatedUnfairLock(initialState: false)
        let secondWaiter = Task {
            let token = try await queue.acquireAsync()
            events.withLock { $0.append("second-acquired") }
            secondAcquired.withLock { $0 = true }
            queue.release(token: token)
        }

        // Cancel consumer while the worker still needs to drain.
        consumer.cancel()
        await workerCancelled.wait()

        // While draining, the queue MUST stay busy, the second waiter MUST stay blocked,
        // and the consumer loop MUST wait for the worker to drain.
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(queue.isBusy == true)
        #expect(secondAcquired.withLock { $0 } == false)
        #expect(consumerFinished.withLock { $0 } == false)

        // Now allow the simulated Metal drain to complete.
        await drainGate.open()
        try await consumer.value
        try await secondWaiter.value

        #expect(consumerFinished.withLock { $0 } == true)
        #expect(secondAcquired.withLock { $0 } == true)
        #expect(queue.isBusy == false)
        #expect(events.withLock { $0 } == ["worker-cancelled", "worker-drained", "second-acquired"])
    }

    @Test
    func `Early break and dropped streams cancel worker and release queue only after drain`() async throws {
        // Subcase 1: consumer breaks out of `for try await` while `stream` remains alive in scope.
        let queue = MLXChatClientQueue()
        let firstToken = try await queue.acquireAsync()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let drainGate = Gate()
        let workerCancelled = Gate()

        let stream = MLXChatClient.makeQueuedStream(queue: queue, token: firstToken) { continuation in
            continuation.yield(.text("first"))
            let waitCancel = Gate()
            await withTaskCancellationHandler {
                await waitCancel.wait()
            } onCancel: {
                Task { await waitCancel.open() }
            }
            events.withLock { $0.append("cancelled") }
            await workerCancelled.open()
            await drainGate.wait()
            events.withLock { $0.append("drained") }
            continuation.finish()
        }

        let secondAcquired = OSAllocatedUnfairLock(initialState: false)
        for try await _ in stream {
            break
        }
        // Even while `stream` is still alive in scope, the iterator's deinit must have
        // cancelled the worker — and the queue must still remain held until drain completes.
        await workerCancelled.wait()
        let secondWaiter = Task {
            let token = try await queue.acquireAsync()
            events.withLock { $0.append("second-acquired") }
            secondAcquired.withLock { $0 = true }
            queue.release(token: token)
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(queue.isBusy == true)
        #expect(secondAcquired.withLock { $0 } == false)
        await drainGate.open()
        try await secondWaiter.value
        withExtendedLifetime(stream) {}

        #expect(queue.isBusy == false)
        #expect(events.withLock { $0 } == ["cancelled", "drained", "second-acquired"])

        // Subcase 2: stream dropped without ever iterating still cancels worker and releases token.
        let dropToken = try await queue.acquireAsync()
        let droppedDrained = Gate()
        do {
            let unused = MLXChatClient.makeQueuedStream(queue: queue, token: dropToken) { continuation in
                let waitCancel = Gate()
                await withTaskCancellationHandler {
                    await waitCancel.wait()
                } onCancel: {
                    Task { await waitCancel.open() }
                }
                await droppedDrained.open()
                continuation.finish()
            }
            _ = unused
        }
        await droppedDrained.wait()
        #expect(await waitUntil { !queue.isBusy })

        // Subcase 3: iterating a temporary (unretained) stream completes without premature cancellation
        // when the sequence wrapper deallocates right after `makeAsyncIterator()` returns.
        func makeTemporaryStream() async throws -> AnyAsyncSequence<ChatResponseChunk> {
            let token = try await queue.acquireAsync()
            return MLXChatClient.makeQueuedStream(queue: queue, token: token) { continuation in
                try? await Task.sleep(nanoseconds: 20_000_000)
                if Task.isCancelled {
                    continuation.finish()
                    return
                }
                continuation.yield(.text("hello"))
                continuation.yield(.text(" world"))
                continuation.finish()
            }
        }
        var collected = ""
        for try await chunk in try await makeTemporaryStream() {
            if let text = chunk.textValue { collected += text }
        }
        #expect(collected == "hello world")
        #expect(queue.isBusy == false)
    }

    @Test
    func `Pre-start cancellation, idempotent release, and stream errors leave queue clean`() async throws {
        let queue = MLXChatClientQueue()

        // Pre-cancelled async acquire throws without occupying the queue.
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await queue.acquireAsync()
        }
        await #expect(throws: CancellationError.self) { _ = try await preCancelled.value }
        #expect(queue.isBusy == false)

        // Waiting async acquire cancelled mid-wait throws and does not block subsequent waiters.
        let holder = try await queue.acquireAsync()
        let cancelledWaiter = Task { try await queue.acquireAsync() }
        try await Task.sleep(nanoseconds: 30_000_000)
        cancelledWaiter.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelledWaiter.value }

        // Duplicate / unknown releases are idempotent and do not corrupt the active holder.
        queue.release(token: UUID())
        #expect(queue.isBusy == true)
        queue.release(token: holder)
        queue.release(token: holder)
        #expect(queue.isBusy == false)

        // Stream throwing an error releases the queue before the error reaches the caller.
        let errorToken = try await queue.acquireAsync()
        let failingStream = MLXChatClient.makeQueuedStream(queue: queue, token: errorToken) { continuation in
            continuation.finish(throwing: StubTestError("boom"))
        }
        await #expect(throws: StubTestError.self) {
            for try await _ in failingStream {}
        }
        #expect(queue.isBusy == false)

        // Pre-cancelled consumer iterating a newly created stream drains and releases cleanly.
        let preCancelStreamToken = try await queue.acquireAsync()
        let preCancelStream = MLXChatClient.makeQueuedStream(queue: queue, token: preCancelStreamToken) { continuation in
            if Task.isCancelled {
                continuation.finish()
                return
            }
            let waitCancel = Gate()
            await withTaskCancellationHandler {
                await waitCancel.wait()
            } onCancel: {
                Task { await waitCancel.open() }
            }
            continuation.finish()
        }
        let preCancelledConsumer = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            for try await _ in preCancelStream {}
        }
        try await preCancelledConsumer.value
        #expect(queue.isBusy == false)
    }

    @Test
    func `Rapid 50x cancel-then-acquire cycles have zero overlap and zero deadlock`() async throws {
        let queue = MLXChatClientQueue()
        let concurrency = OSAllocatedUnfairLock(initialState: (active: 0, maxActive: 0, completed: 0))

        for _ in 0 ..< 50 {
            let token = try await queue.acquireAsync()
            let yielded = Gate()
            let stream = MLXChatClient.makeQueuedStream(queue: queue, token: token) { continuation in
                concurrency.withLock {
                    $0.active += 1
                    $0.maxActive = max($0.maxActive, $0.active)
                }
                defer {
                    concurrency.withLock {
                        $0.active -= 1
                        $0.completed += 1
                    }
                }
                continuation.yield(.text("chunk"))
                await yielded.open()
                let waitCancel = Gate()
                await withTaskCancellationHandler {
                    await waitCancel.wait()
                } onCancel: {
                    Task { await waitCancel.open() }
                }
                // Short deterministic post-cancel drain window.
                try? await Task.sleep(nanoseconds: 2_000_000)
                continuation.finish()
            }

            let gotChunk = Gate()
            let consumer = Task {
                for try await _ in stream {
                    await gotChunk.open()
                }
            }
            await yielded.wait()
            await gotChunk.wait()
            consumer.cancel()
            try await consumer.value
            #expect(queue.isBusy == false)
        }

        let finalStats = concurrency.withLock { $0 }
        #expect(finalStats.active == 0)
        #expect(finalStats.maxActive == 1)
        #expect(finalStats.completed == 50)
        #expect(queue.isBusy == false)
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

        // The cancelled stream must hand the MLX queue back cleanly after draining, or this request hangs/overlaps.
        let followUp = try await client.chat(body: ChatRequestBody(messages: [.user(content: .text("Say HELLO"))], maxCompletionTokens: 32, temperature: 0.0))
        #expect(!followUp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test(.enabled(if: TestHelpers.isMLXModelAvailable))
    func `Rapid mid-stream cancellations followed by immediate real MLX inference never overlap or deadlock`() async throws {
        let client = makeClient()
        for cycle in 1 ... 3 {
            let (started, startedContinuation) = AsyncStream<Void>.makeStream()
            let consumer = Task {
                defer { startedContinuation.finish() }
                let stream = try await client.streamingChat(body: ChatRequestBody(
                    messages: [.user(content: .text("Cycle \(cycle): count from 1 to 200, one number per line."))],
                    maxCompletionTokens: 512, temperature: 0.0
                ))
                var received = 0
                for try await chunk in stream {
                    guard chunk.textValue != nil || chunk.reasoningValue != nil else { continue }
                    received += 1
                    if received == 4 {
                        startedContinuation.yield()
                    }
                }
                return received
            }
            for await _ in started {
                break
            }
            consumer.cancel()
            let received = try await consumer.value
            #expect(received >= 4)
        }
        let finalReply = try await client.chat(body: ChatRequestBody(
            messages: [.user(content: .text("Reply with OK."))],
            maxCompletionTokens: 16, temperature: 0.0
        ))
        #expect(!finalReply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
