import Foundation

public final class RemoteCompletionsChatClient: ChatService {
    public let model: String, baseURL: String?, path: String?, apiKey: String?
    public let errorCollector = ErrorCollector.new()
    public let additionalHeaders: [String: String]
    public nonisolated(unsafe) let additionalBodyField: [String: Any]

    public enum Error: Swift.Error { case invalidURL, invalidApiKey, invalidData }

    let dependencies: RemoteClientDependencies

    public convenience init(
        model: String, baseURL: String? = nil, path: String? = nil, apiKey: String? = nil,
        additionalHeaders: [String: String] = [:], additionalBodyField: [String: Any] = [:]
    ) {
        self.init(
            model: model, baseURL: baseURL, path: path, apiKey: apiKey,
            additionalHeaders: additionalHeaders, additionalBodyField: additionalBodyField, dependencies: .live
        )
    }

    public init(
        model: String, baseURL: String? = nil, path: String? = nil, apiKey: String? = nil,
        additionalHeaders: [String: String] = [:], additionalBodyField: [String: Any] = [:],
        dependencies: RemoteClientDependencies
    ) {
        self.model = model
        self.baseURL = baseURL
        self.path = path
        self.apiKey = apiKey
        self.additionalHeaders = additionalHeaders
        self.additionalBodyField = additionalBodyField
        self.dependencies = dependencies
    }

    public func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        try await streamingChat(body: body, onToolDelta: nil)
    }

    public func streamingChat(
        body: ChatRequestBody,
        onToolDelta: (@Sendable (ToolRequest) -> Void)?
    ) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        let request = try makeURLRequest(body: resolve(body: body, stream: true))
        let modelName = model
        logger.info("starting streaming request to model: \(modelName) with \(body.messages.count) messages, temperature: \(body.temperature ?? 1.0)")

        let dependencies = dependencies
        let chunkDecoder = dependencies.chunkDecoderFactory()
        let collectError: @Sendable (Swift.Error) async -> Void = { [weak self] in await self?.collect(error: $0) }

        return makeRemoteChunkStream { continuation in
            var canDecodeReasoningContent = true
            var reducer = ReasoningStreamReducer(parser: dependencies.reasoningParser)
            var toolCallCollector = CompletionToolCollector()
            var chunkCount = 0, totalContentLength = 0

            for await event in dependencies.eventSourceFactory.makeDataTask(for: request).events() {
                guard let data = await ssePayload(from: event, collectError: collectError) else { continue }
                do {
                    var response = try chunkDecoder.decode(ChatCompletionChunk.self, from: data)
                    if response.choices.contains(where: { !($0.delta.reasoning ?? "").isEmpty || !($0.delta.reasoningContent ?? "").isEmpty }) {
                        canDecodeReasoningContent = false
                    }
                    if canDecodeReasoningContent {
                        reducer.process(contentSegments: response.choices.compactMap(\.delta.content), into: &response)
                    }
                    chunkCount += 1
                    for choice in response.choices {
                        for toolDelta in choice.delta.toolCalls ?? [] {
                            if let snapshot = toolCallCollector.submit(delta: toolDelta) {
                                onToolDelta?(snapshot)
                            }
                        }
                        if let content = choice.delta.content {
                            totalContentLength += content.count
                        }
                        Self.yieldDelta(choice.delta, to: continuation)
                    }
                } catch {
                    if let text = String(data: data, encoding: .utf8) {
                        logger.log("text content associated with this error \(text)")
                    }
                    await collectError(error)
                }
                // Always extract server errors after decoding so structured API errors override generic DecodingErrors.
                if let decodeError = dependencies.errorExtractor.extractError(from: data) {
                    await collectError(decodeError)
                }
            }

            for leftover in reducer.flushRemaining() {
                for choice in leftover.choices {
                    Self.yieldDelta(choice.delta, to: continuation)
                }
            }
            toolCallCollector.finalizeCurrentDeltaContent()
            for call in toolCallCollector.pendingRequests {
                continuation.yield(.tool(call))
            }
            logger.info("streaming completed: received \(chunkCount) chunks, total content length: \(totalContentLength), tool calls: \(toolCallCollector.pendingRequests.count)")
        }
    }

    private static func yieldDelta(_ delta: ChatCompletionChunk.Choice.Delta, to continuation: AsyncStream<ChatResponseChunk>.Continuation) {
        if let reasoning = delta.reasoningContent ?? delta.reasoning, !reasoning.isEmpty {
            continuation.yield(.reasoning(reasoning))
        }
        if let content = delta.content {
            continuation.yield(.text(content))
        }
        for image in delta.images ?? [] {
            if let parsed = parseDataURL(image.imageURL.url) {
                continuation.yield(.image(parsed))
            }
        }
    }

    func makeURLRequest(body: ChatRequestBody) throws -> URLRequest {
        try RemoteCompletionsChatRequestBuilder(baseURL: baseURL, path: path, apiKey: apiKey, additionalHeaders: additionalHeaders)
            .makeRequest(body: body, additionalField: additionalBodyField)
    }

    func resolve(body: ChatRequestBody, stream: Bool) -> ChatRequestBody {
        prepareChatRequestBody(body, model: model, stream: stream, sanitizer: dependencies.requestSanitizer)
    }

    func collect(error: Swift.Error) async {
        await collectRemoteError(error, into: errorCollector, extractor: dependencies.errorExtractor)
    }
}

struct CompletionToolCollector {
    private struct ActiveCall {
        var name = "", arguments = ""
        var providerID: String?, fallbackID: String?
        var extraFields: [String: AnyCodingValue] = [:]
        var lastEmitted: ToolRequest?

        mutating func resolvedID() -> String {
            if let trimmed = providerID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
            let id = fallbackID ?? UUID().uuidString
            fallbackID = id
            return id
        }
    }

    private var current = ActiveCall()
    private var currentIndex: Int?
    var pendingRequests: [ToolRequest] = []

    mutating func submit(delta: ChatCompletionChunk.Choice.Delta.ToolCall) -> ToolRequest? {
        let deltaExtraFields = delta.extraFields ?? [:]
        guard delta.function != nil || !deltaExtraFields.isEmpty else { return nil }

        if startsNewCall(delta) {
            finalizeCurrentDeltaContent()
        }
        currentIndex = delta.index
        // The first id names the call; a fragment carrying another id (see `startsNewCall`) does not rename it.
        if let id = delta.id, !id.isEmpty, (current.providerID ?? "").isEmpty {
            current.providerID = id
        }
        // Provider fields arrive whole on one delta; later keys replace earlier ones rather than concatenating.
        current.extraFields.merge(deltaExtraFields) { _, new in new }

        if let name = delta.function?.name, !name.isEmpty {
            if current.name.isEmpty || name.hasPrefix(current.name) {
                current.name = name
            } else {
                current.name.append(name)
            }
        }
        if let arguments = delta.function?.arguments {
            current.arguments.append(arguments)
        }

        guard !current.name.isEmpty else { return nil }
        let snapshot = ToolRequest(id: current.resolvedID(), name: current.name, args: current.arguments, extraFields: current.extraFields)
        guard snapshot != current.lastEmitted else { return nil }
        current.lastEmitted = snapshot
        return snapshot
    }

    /// Decides whether a delta begins another call or continues the current one:
    /// - A different `index` always starts a new call (OpenAI numbers parallel calls 0, 1, ...).
    /// - Within one index, a different non-empty id starts a new call (Gemini omits `index`; some servers send index 0),
    ///   except when `delta` has no name while current arguments are still incomplete JSON.
    /// - Same, empty, or missing id never starts a new call by itself.
    /// - Without usable ids, a name starts a new call once arguments are complete JSON; while open, repeated/grown
    ///   names (llama.cpp) or pre-argument fragments continue the current call.
    private func startsNewCall(_ delta: ChatCompletionChunk.Choice.Delta.ToolCall) -> Bool {
        if currentIndex != delta.index {
            return true
        }
        guard !current.name.isEmpty || !current.arguments.isEmpty else { return false }

        let deltaID = delta.id ?? "", deltaName = delta.function?.name ?? "", currentID = current.providerID ?? ""
        if !deltaID.isEmpty, !currentID.isEmpty {
            guard deltaID != currentID else { return false }
            return !(deltaName.isEmpty && !Self.isCompleteJSON(current.arguments))
        }
        guard !deltaName.isEmpty, !current.name.isEmpty else { return false }
        if Self.isCompleteJSON(current.arguments) {
            return true
        }
        return !(deltaName == current.name || deltaName.hasPrefix(current.name) || current.arguments.isEmpty)
    }

    static func isCompleteJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    mutating func finalizeCurrentDeltaContent() {
        defer { current = ActiveCall() }
        guard !current.name.isEmpty || !current.arguments.isEmpty else { return }
        let call = ToolRequest(id: current.resolvedID(), name: current.name, args: current.arguments, extraFields: current.extraFields)
        logger.debug("tool call finalized: \(call.name) with args: \(call.args)")
        pendingRequests.append(call)
    }
}

struct RemoteCompletionsChatResponseDecoder {
    private struct Response: Decodable { let choices: [Choice]? }
    private struct Choice: Decodable { let message: Message? }
    private struct Message: Decodable {
        let content: String?, toolCalls: [ChatCompletionChunk.Choice.Delta.ToolCall]?, images: [CompletionImage]?
        enum CodingKeys: String, CodingKey {
            case content, images // `images` expected for providers like google/gemini-2.5-flash-image
            case toolCalls = "tool_calls"
        }
    }

    let decoder: JSONDecoding
    init(decoder: JSONDecoding = JSONDecoderWrapper()) {
        self.decoder = decoder
    }

    func decodeResponse(from data: Data) throws -> [ChatResponseChunk] {
        let payload = try decoder.decode(Response.self, from: data)
        guard let message = payload.choices?.first?.message else { return [.text("")] }
        if let toolCall = message.toolCalls?.first, let function = toolCall.function, let name = function.name {
            return [.tool(ToolRequest(id: toolCall.id ?? UUID().uuidString, name: name, args: function.arguments ?? "{}", extraFields: toolCall.extraFields))]
        }
        if let url = message.images?.first?.imageURL.url, let image = parseDataURL(url) {
            return [.image(image)]
        }
        return [.text(message.content ?? "")]
    }
}
