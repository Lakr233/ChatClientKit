@preconcurrency internal import MLXLMCommon
import Foundation

private struct UnsafeSendableBox<Value>: @unchecked Sendable { let value: Value }

private final class CancelOnDeinit: @unchecked Sendable {
    let workerTask: Task<Void, Never>
    private let lock = NSLock()
    private var armed = true

    init(workerTask: Task<Void, Never>) {
        self.workerTask = workerTask
    }

    func disarm() {
        lock.withLock { armed = false }
    }

    deinit {
        if lock.withLock({ armed }) {
            workerTask.cancel()
        }
    }
}

private struct QueuedAsyncSequence: AsyncSequence, Sendable {
    typealias Element = ChatResponseChunk

    let stream: AsyncThrowingStream<ChatResponseChunk, Error>
    let streamCancel: CancelOnDeinit

    struct AsyncIterator: AsyncIteratorProtocol {
        var inner: AsyncThrowingStream<ChatResponseChunk, Error>.AsyncIterator
        let iteratorCancel: CancelOnDeinit
        var finished = false

        mutating func next() async throws -> ChatResponseChunk? {
            guard !finished else { return nil }
            let workerTask = iteratorCancel.workerTask
            if Task.isCancelled {
                finished = true
                workerTask.cancel()
                await workerTask.value
                return nil
            }
            do {
                let nextChunk = try await withTaskCancellationHandler {
                    try await inner.next()
                } onCancel: {
                    workerTask.cancel()
                }
                if let nextChunk, !Task.isCancelled {
                    return nextChunk
                }
                finished = true
                workerTask.cancel()
                await workerTask.value
                return nil
            } catch {
                finished = true
                workerTask.cancel()
                await workerTask.value
                throw error
            }
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        streamCancel.disarm()
        return AsyncIterator(
            inner: stream.makeAsyncIterator(),
            iteratorCancel: CancelOnDeinit(workerTask: streamCancel.workerTask)
        )
    }
}

@available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
extension MLXChatClient {
    static func makeQueuedStream(
        queue: MLXChatClientQueue,
        token: UUID,
        operation: @escaping @Sendable (AsyncThrowingStream<ChatResponseChunk, Error>.Continuation) async -> Void
    ) -> AnyAsyncSequence<ChatResponseChunk> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: ChatResponseChunk.self)
        let workerTask = Task(priority: .userInitiated) {
            defer { queue.release(token: token) }
            await operation(continuation)
        }
        continuation.onTermination = { @Sendable reason in
            guard case .cancelled = reason else { return }
            logger.debug("stream cancelled before completion for token: \(token.uuidString)")
            workerTask.cancel()
        }
        return QueuedAsyncSequence(
            stream: stream,
            streamCancel: CancelOnDeinit(workerTask: workerTask)
        ).eraseToAnyAsyncSequence()
    }

    func streamingChatCompletionRequestExecute(body: ChatRequestBody, token: UUID) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        let userInput = try userInput(body: body)
        let parameters = generateParameters(body: body)
        let container = try await coordinator.container(for: modelConfiguration, kind: preferredKind)
        let (kindLabel, modelName) = (preferredKind == .vlm ? "VLM" : "LLM", modelConfiguration.name)
        logger.info("successfully loaded \(kindLabel) model: \(modelName)")

        // Extract tools before `perform(nonSendable:)` consumes `userInput`.
        let toolSpecs = userInput.tools
        let prepared = try await container.perform(nonSendable: userInput) { context, lockedInput in
            let input = try await context.processor.prepare(input: lockedInput)
            let toolCallFormat = modelConfiguration.toolCallFormat ?? context.configuration.toolCallFormat ?? .json
            return UnsafeSendableBox(value: (input, context, toolCallFormat))
        }
        try Task.checkCancellation()

        let toolChoice = body.toolChoice
        return Self.makeQueuedStream(queue: queue, token: token) { continuation in
            let (input, context, toolCallFormat) = prepared.value
            var toolStream = MLXToolStreamState(format: toolCallFormat, tools: toolSpecs, toolChoice: toolChoice)
            var decoder = ChunkDecoder(context: context, input: input)

            do {
                try Task.checkCancellation()
                let (tokenStream, generationTask) = try MLXLMCommon.generateTokensTask(input: input, parameters: parameters, context: context)
                defer { generationTask.cancel() }

                var generatedTokens: [Int] = []
                await withTaskCancellationHandler {
                    for await generation in tokenStream {
                        if Task.isCancelled {
                            logger.debug("cancelling current inference due to Task.isCancelled")
                            generationTask.cancel()
                            break
                        }
                        guard case let .token(token) = generation else { continue }
                        generatedTokens.append(token)
                        let (segments, shouldStop) = decoder.decode(tokens: generatedTokens)
                        for chunk in toolStream.process(segments) {
                            continuation.yield(chunk)
                        }
                        if shouldStop {
                            logger.info("reached an additional terminating token")
                            generationTask.cancel()
                            break
                        }
                    }
                } onCancel: {
                    generationTask.cancel()
                }
                await generationTask.value

                if Task.isCancelled {
                    logger.info("inference cancelled, drained after \(generatedTokens.count) tokens")
                    continuation.finish()
                    return
                }

                let (finalSegments, outputLength) = decoder.finalize(tokens: generatedTokens)
                for chunk in toolStream.process(finalSegments) {
                    continuation.yield(chunk)
                }
                for chunk in toolStream.finish() {
                    continuation.yield(chunk)
                }

                logger.info("inference completed, total output length: \(outputLength)")
                continuation.finish()
            } catch is CancellationError {
                logger.info("inference cancelled for token: \(token.uuidString)")
                continuation.finish()
            } catch {
                logger.error("inference failed: \(error.localizedDescription)")
                continuation.finish(throwing: error)
            }
        }
    }
}

struct MLXToolStreamState {
    private let processor: ToolCallProcessor?
    private let inferredMistralToolName: String?
    private var pendingMistralOutputs: [ToolCallProcessor.Output] = []

    init(format: ToolCallFormat, tools: [[String: any Sendable]]?, toolChoice: ChatRequestBody.ToolChoice? = nil) {
        processor = tools.flatMap { $0.isEmpty ? nil : ToolCallProcessor(format: format, tools: $0) }
        let singleFn = format == .mistral && toolChoice != nil && toolChoice != .auto && tools?.count == 1
            ? tools?[0]["function"] as? [String: any Sendable] : nil
        inferredMistralToolName = singleFn?["name"] as? String
    }

    fileprivate init(processor: ToolCallProcessor?) {
        self.processor = processor
        inferredMistralToolName = nil
    }

    mutating func process(_ segments: [ReasoningEventEmitter.Segment]) -> [ChatResponseChunk] {
        segments.flatMap { segment -> [ChatResponseChunk] in
            switch segment {
            case let .reasoning(text): [.reasoning(text)]
            case let .response(text): processContent(text)
            }
        }
    }

    mutating func process(_ generatedChunk: ChatCompletionChunk) -> [ChatResponseChunk] {
        process(generatedChunk.choices.flatMap { choice -> [ReasoningEventEmitter.Segment] in
            var segments: [ReasoningEventEmitter.Segment] = []
            if let reasoning = choice.delta.reasoningContent {
                segments.append(.reasoning(reasoning))
            }
            if let content = choice.delta.content {
                segments.append(.response(content))
            }
            return segments
        })
    }

    mutating func finish() -> [ChatResponseChunk] {
        guard let processor else { return [] }
        let eosOutputs = processor.processEOSOutputs()
        guard let toolName = inferredMistralToolName else { return eosOutputs.compactMap(responseChunk) }

        let outputs = pendingMistralOutputs + eosOutputs
        pendingMistralOutputs.removeAll(keepingCapacity: true)
        let hasToolCall = outputs.contains {
            if case .toolCall = $0 {
                true
            } else {
                false
            }
        }
        if !hasToolCall, let arguments = bareToolArguments(from: outputs, toolName: toolName) {
            return [.tool(ToolRequest(name: toolName, args: arguments))]
        }
        return outputs.compactMap(responseChunk)
    }

    private mutating func processContent(_ content: String) -> [ChatResponseChunk] {
        guard let processor else { return [.text(content)] }
        let outputs = processor.processChunkOutputs(content)
        guard inferredMistralToolName == nil else {
            pendingMistralOutputs.append(contentsOf: outputs)
            return []
        }
        return outputs.compactMap(responseChunk)
    }

    private func bareToolArguments(from outputs: [ToolCallProcessor.Output], toolName: String) -> String? {
        let text = outputs.reduce(into: "") {
            if case let .response(value) = $1 {
                $0 += value
            }
        }
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return sortedJSON((object["name"] as? String == toolName ? object["arguments"] as? [String: Any] : nil) ?? object)
    }
}

func responseChunks(from generatedChunk: ChatCompletionChunk, toolProcessor: ToolCallProcessor?) -> [ChatResponseChunk] {
    var state = MLXToolStreamState(processor: toolProcessor)
    return state.process(generatedChunk)
}

func responseChunk(from output: ToolCallProcessor.Output) -> ChatResponseChunk? {
    switch output {
    case let .response(text): return .text(text)
    case let .toolCall(call):
        let args = sortedJSON(call.function.arguments.mapValues { $0.anyValue }) ?? "{}"
        return .tool(ToolRequest(id: call.id, name: call.function.name, args: args))
    case let .rejectedToolCall(rejected):
        // Tool-call-shaped protocol residue, not assistant text — never surface to the UI.
        logger.warning("dropping rejected tool call: \(rejected.reason.rawValue)")
        return nil
    }
}

private struct ChunkDecoder {
    private let tokenizer: any Tokenizer
    private var reasoningEmitter: ReasoningEventEmitter?
    private var emittedLength = 0
    private var trimLeadingWhitespace = true

    init(context: ModelContext, input: LMInput) {
        tokenizer = context.tokenizer
        guard let config = context.configuration.reasoningConfig else { return }
        let prompt = tokenizer.decode(tokenIds: input.text.tokens.asArray(Int.self))
        let primed = ReasoningEventEmitter.promptEndsInsideReasoning(renderedPromptTail: prompt, config: config)
        reasoningEmitter = ReasoningEventEmitter(config: config, primedInside: primed)
    }

    mutating func decode(tokens: [Int]) -> (segments: [ReasoningEventEmitter.Segment], shouldStop: Bool) {
        var text = tokenizer.decode(tokenIds: tokens)
        // Hold incomplete multi-byte UTF-8 sequences until the next token completes them.
        while text.hasSuffix("\u{FFFD}") {
            text.removeLast()
        }
        let segments = emitDelta(from: text)
        emittedLength = text.count
        return (segments, ChatClientConstants.additionalTerminatingTokens.contains { text.hasSuffix($0) })
    }

    mutating func finalize(tokens: [Int]) -> (segments: [ReasoningEventEmitter.Segment], outputLength: Int) {
        // Decode without stripping U+FFFD so any trailing malformed bytes flush at EOS.
        let output = tokenizer.decode(tokenIds: tokens)
        let tail = emitDelta(from: output)
        emittedLength = output.count
        return (tail + trimLeading(reasoningEmitter?.finalize() ?? []), output.count)
    }

    private mutating func emitDelta(from text: String) -> [ReasoningEventEmitter.Segment] {
        guard emittedLength < text.count else { return [] }
        let delta = String(text.dropFirst(emittedLength))
        return trimLeading(reasoningEmitter?.process(delta) ?? [.response(delta)])
    }

    private mutating func trimLeading(_ segments: [ReasoningEventEmitter.Segment]) -> [ReasoningEventEmitter.Segment] {
        segments.compactMap { segment -> ReasoningEventEmitter.Segment? in
            let (raw, isReasoning): (String, Bool) = switch segment {
            case let .reasoning(v): (v, true)
            case let .response(v): (v, false)
            }
            let text = trimLeadingWhitespace ? raw.trimmingCharactersFromStart(in: .whitespacesAndNewlines) : raw
            if trimLeadingWhitespace {
                trimLeadingWhitespace = text.isEmpty
            }
            return text.isEmpty ? nil : (isReasoning ? .reasoning(text) : .response(text))
        }
    }
}

private func sortedJSON(_ object: [String: Any]) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
    return String(data: data, encoding: .utf8)
}
