import Foundation

public class RemoteResponsesChatClient: ChatService, @unchecked Sendable {
    public let model: String, baseURL: String?, path: String?, apiKey: String?
    public let errorCollector = ErrorCollector.new()
    public let additionalHeaders: [String: String]
    public nonisolated(unsafe) let additionalBodyField: [String: Any]

    public enum Error: Swift.Error { case invalidURL, invalidApiKey, invalidData }

    let dependencies: RemoteClientDependencies
    var session: URLSessioning {
        dependencies.session
    }

    var responseDecoderFactory: @Sendable () -> JSONDecoding {
        dependencies.responseDecoderFactory
    }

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
        logger.info("starting streaming responses request to model: \(modelName) with \(body.messages.count) messages, temperature: \(body.temperature ?? 1.0)")

        let dependencies = dependencies
        let chunkDecoder = dependencies.chunkDecoderFactory()
        let collectError: @Sendable (Swift.Error) async -> Void = { [weak self] in await self?.collect(error: $0) }

        return makeRemoteChunkStream { continuation in
            var toolCollector = ResponsesToolCallCollector()
            var streamedIDs: Set<String> = []
            var chunkCount = 0, totalContentLength = 0

            for await event in dependencies.eventSourceFactory.makeDataTask(for: request).events() {
                guard let data = await ssePayload(from: event, collectError: collectError) else { continue }
                // Extract server error payloads before decoding stream events.
                if let decodeError = dependencies.errorExtractor.extractError(from: data) {
                    await collectError(decodeError)
                    continue
                }
                do {
                    let payload = try chunkDecoder.decode(ResponsesStreamEvent.self, from: data)
                    if let streamError = payload.streamError() {
                        await collectError(streamError)
                        continue
                    }
                    if let chunk = Self.handle(payload, toolCollector: &toolCollector, streamedIDs: &streamedIDs, onToolDelta: onToolDelta) {
                        chunkCount += 1
                        if case let .text(text) = chunk {
                            totalContentLength += text.count
                        }
                        continuation.yield(chunk)
                    }
                } catch {
                    await collectError(error)
                }
            }

            let pendingCalls = toolCollector.finalizeRequests()
            for call in pendingCalls {
                continuation.yield(.tool(call))
            }
            logger.info("responses streaming completed: received \(chunkCount) chunks, total content length: \(totalContentLength), tool calls: \(pendingCalls.count)")
        }
    }

    private static func handle(
        _ payload: ResponsesStreamEvent,
        toolCollector: inout ResponsesToolCallCollector,
        streamedIDs: inout Set<String>,
        onToolDelta: (@Sendable (ToolRequest) -> Void)?
    ) -> ChatResponseChunk? {
        switch payload.type {
        case "response.output_text.delta", "response.reasoning_text.delta", "response.reasoning_summary_text.delta":
            guard let delta = payload.delta else { return nil }
            if let key = payload.dedupKey {
                streamedIDs.insert(key)
            }
            return payload.type == "response.output_text.delta" ? .text(delta) : .reasoning(delta)
        case "response.output_text.done", "response.reasoning_text.done", "response.reasoning_summary_text.done":
            guard let text = payload.text, !text.isEmpty else { return nil }
            if let key = payload.dedupKey, !streamedIDs.insert(key).inserted {
                return nil
            }
            return payload.type == "response.output_text.done" ? .text(text) : .reasoning(text)
        case "response.refusal.delta":
            return payload.delta.map(ChatResponseChunk.text)
        case "response.refusal.done":
            return (payload.refusal ?? payload.text ?? payload.delta).map(ChatResponseChunk.text)
        case "response.function_call_arguments.delta", "response.tool_call_arguments.delta":
            if let itemID = payload.itemID,
               let snapshot = toolCollector.update(itemID: itemID, name: payload.name, arguments: payload.delta, append: true)
            {
                onToolDelta?(snapshot)
            }
            return nil
        case "response.function_call_arguments.done", "response.tool_call_arguments.done":
            if let itemID = payload.itemID,
               let snapshot = toolCollector.update(itemID: itemID, name: payload.name, arguments: payload.arguments)
            {
                onToolDelta?(snapshot)
            }
            return nil
        case "response.output_item.added", "response.output_item.done":
            if let item = payload.item, item.isToolCall,
               let snapshot = toolCollector.update(itemID: item.id, callID: item.callId, name: item.resolvedToolName, arguments: item.resolvedToolArguments)
            {
                onToolDelta?(snapshot)
            }
            return nil
        default:
            return nil
        }
    }

    func makeURLRequest(body: ResponsesRequestBody) throws -> URLRequest {
        try RemoteResponsesRequestBuilder(baseURL: baseURL, path: path, apiKey: apiKey, additionalHeaders: additionalHeaders)
            .makeRequest(body: body, additionalField: additionalBodyField)
    }

    func resolve(body: ChatRequestBody, stream: Bool) -> ResponsesRequestBody {
        let sanitized = prepareChatRequestBody(body, model: model, stream: stream, sanitizer: dependencies.requestSanitizer)
        return ResponsesRequestTransformer().makeRequestBody(from: sanitized, model: model, stream: stream)
    }

    func collect(error: Swift.Error) async {
        await collectRemoteError(error, into: errorCollector, extractor: dependencies.errorExtractor)
    }
}

private struct ResponsesStreamEvent: Decodable {
    let type: String
    let delta: String?, text: String?, name: String?, arguments: String?, itemID: String?
    let response: ResponsesAPIResponse?, item: ResponsesOutputItem?, error: ResponsesErrorPayload?
    let message: String?, summaryIndex: Int?, refusal: String?

    enum CodingKeys: String, CodingKey {
        case type, delta, text, name, arguments, response, item, error, message, refusal
        case itemID = "item_id", summaryIndex = "summary_index"
    }

    var dedupKey: String? {
        guard let itemID else { return nil }
        return type.contains("summary") ? "\(itemID)_summary_\(summaryIndex ?? 0)" : itemID
    }

    func streamError() -> Swift.Error? {
        let description: String
        switch type {
        case "response.failed": description = response?.error?.message ?? response?.status ?? "Response did not complete"
        case "error": description = (error != nil ? error?.message : message) ?? "Unknown error"
        default: return nil
        }
        return NSError(domain: "Server Error", code: 0, userInfo: [NSLocalizedDescriptionKey: description])
    }
}

private struct ResponsesToolCallCollector {
    private struct Pending { var id: String, name = "", arguments = "" }

    private var storage: [String: Pending] = [:]
    private var order: [String] = []
    private var aliases: [String: String] = [:]
    private var lastEmitted: [String: ToolRequest] = [:]

    mutating func update(
        itemID: String?, callID: String? = nil, name: String?, arguments: String?, append: Bool = false
    ) -> ToolRequest? {
        let identifier = canonicalIdentifier(itemID: itemID, callID: callID)
        if let itemID, !itemID.isEmpty {
            aliases[itemID] = identifier
        }
        if let callID, !callID.isEmpty {
            aliases[callID] = identifier
        }

        var pending = storage[identifier] ?? Pending(id: identifier)
        // Rebind arguments buffered under `item_id` (e.g. fc_1) when a later item reveals `call_id`.
        if let itemID, itemID != identifier, let existing = storage.removeValue(forKey: itemID) {
            if pending.name.isEmpty {
                pending.name = existing.name
            }
            if pending.arguments.isEmpty {
                pending.arguments = existing.arguments
            }
            order.removeAll { $0 == itemID }
            lastEmitted.removeValue(forKey: itemID)
        }
        if let name, !append || pending.name.isEmpty {
            pending.name = name
        }
        if let arguments {
            if append {
                pending.arguments.append(arguments)
            } else {
                pending.arguments = arguments
            }
        }
        storage[identifier] = pending
        if !order.contains(identifier) {
            order.append(identifier)
        }

        guard !pending.name.isEmpty else { return nil }
        let snapshot = ToolRequest(id: pending.id, name: pending.name, args: pending.arguments)
        guard lastEmitted[identifier] != snapshot else { return nil }
        lastEmitted[identifier] = snapshot
        return snapshot
    }

    func finalizeRequests() -> [ToolRequest] {
        order.map { id in
            let pending = storage[id] ?? Pending(id: id)
            return ToolRequest(id: pending.id, name: pending.name, args: pending.arguments)
        }
    }

    private func canonicalIdentifier(itemID: String?, callID: String?) -> String {
        if let callID, !callID.isEmpty {
            return aliases[callID] ?? callID
        }
        if let itemID, !itemID.isEmpty {
            return aliases[itemID] ?? itemID
        }
        return UUID().uuidString
    }
}

struct RemoteResponsesChatResponseDecoder {
    let decoder: JSONDecoding
    init(decoder: JSONDecoding = JSONDecoderWrapper()) {
        self.decoder = decoder
    }

    func decodeResponse(from data: Data) throws -> [ChatResponseChunk] {
        let items = try decoder.decode(ResponsesAPIResponse.self, from: data).output ?? []
        var chunks: [ChatResponseChunk] = []
        let reasoning = items.flatMap { $0.content ?? [] }.compactMap(\.reasoningTextContent).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !reasoning.isEmpty {
            chunks.append(.reasoning(reasoning))
        }
        let text = items.compactMap(\.textContent).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            chunks.append(.text(text))
        }
        chunks.append(contentsOf: items.compactMap { $0.asToolRequest().map(ChatResponseChunk.tool) })
        return chunks.isEmpty ? [.text("")] : chunks
    }
}

struct ResponsesAPIResponse: Decodable {
    let output: [ResponsesOutputItem]?, status: String?, error: ResponsesErrorPayload?
}

struct ResponsesOutputItem: Decodable {
    struct FunctionPayload: Decodable { let name: String?, arguments: String? }

    let id: String?, type: String?, role: String?, content: [ResponsesContentPart]?
    let name: String?, callId: String?, arguments: String?, function: FunctionPayload?

    enum CodingKeys: String, CodingKey {
        case id, type, role, content, name, arguments, function
        case callId = "call_id"
    }

    var isToolCall: Bool {
        type == "function_call" || type == "tool_call"
    }

    var resolvedToolName: String? {
        name ?? function?.name
    }

    var resolvedToolArguments: String? {
        arguments ?? function?.arguments
    }

    var textContent: String? {
        guard type == "message", role == nil || role == "assistant" else { return nil }
        let segments = content?.compactMap(\.resolvedContent) ?? []
        return segments.isEmpty ? nil : segments.joined()
    }

    func asToolRequest() -> ToolRequest? {
        guard isToolCall else { return nil }
        return ToolRequest(id: callId ?? id ?? UUID().uuidString, name: resolvedToolName ?? "tool", args: resolvedToolArguments ?? "{}")
    }
}

struct ResponsesContentPart: Decodable {
    let type: String, text: String?

    var resolvedContent: String? {
        switch type {
        case "output_text", "input_text": text
        case let value where value.contains("refusal"): text ?? "[REFUSAL]"
        case let value where value.contains("audio"): text ?? "[AUDIO]"
        case let value where value.contains("image"): text ?? "[IMAGE]"
        case let value where value.contains("file"): text ?? "[FILE]"
        default: nil
        }
    }

    var reasoningTextContent: String? {
        type.contains("reasoning") ? text : nil
    }
}

struct ResponsesErrorPayload: Decodable { let message: String? }
