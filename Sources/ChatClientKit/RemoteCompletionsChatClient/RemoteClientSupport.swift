import Foundation

typealias RemoteCompletionsChatRequestBuilder = RemoteRequestBuilder<ChatRequestBody>
typealias RemoteResponsesRequestBuilder = RemoteRequestBuilder<ResponsesRequestBody>

struct RemoteRequestBuilder<Body: Encodable> {
    let baseURL: String?, path: String?, apiKey: String?
    var additionalHeaders: [String: String]
    var encoder: JSONEncoder = .stableRequestEncoder

    private var invalidURLError: any Swift.Error {
        if Body.self == ResponsesRequestBody.self {
            return RemoteResponsesChatClient.Error.invalidURL
        }
        return RemoteCompletionsChatClient.Error.invalidURL
    }

    func makeRequest(body: Body, additionalField: [String: Any]) throws -> URLRequest {
        let normalizedPath = path.map { $0.isEmpty || $0.hasPrefix("/") ? $0 : "/\($0)" } ?? ""
        guard let baseURL, var components = URLComponents(string: baseURL),
              let pathComponents = URLComponents(string: normalizedPath)
        else {
            logger.error("invalid URL components from baseURL: \(baseURL ?? "nil"), path: \(normalizedPath)")
            throw invalidURLError
        }
        components.path += pathComponents.path
        components.queryItems = pathComponents.queryItems
        guard let url = components.url else {
            logger.error("failed to construct final URL from components")
            throw invalidURLError
        }

        logger.debug("constructed request URL: \(url.absoluteString)")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let chatBody = body as? ChatRequestBody {
            encoder.userInfo[.preservesReasoningContent] = chatBody.preservesReasoningContent
        }
        request.httpBody = try encoder.encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let trimmedApiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmedApiKey.isEmpty {
            request.setValue("Bearer \(trimmedApiKey)", forHTTPHeaderField: "Authorization")
        }
        for (key, value) in additionalHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if !additionalField.isEmpty {
            var dictionary = try (request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
            dictionary.merge(additionalField) { _, new in new }
            // Sorted keys preserve prompt prefix caching on servers such as llama.cpp.
            request.httpBody = try JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys])
        }
        return request
    }
}

func prepareChatRequestBody(_ body: ChatRequestBody, model: String, stream: Bool, sanitizer: RequestSanitizing) -> ChatRequestBody {
    var requestBody = body.mergingAdjacentAssistantMessages()
    requestBody.model = model
    requestBody.stream = stream
    return sanitizer.sanitize(requestBody)
}

func collectRemoteError(_ error: Swift.Error, into errorCollector: ErrorCollector, extractor: RemoteCompletionsChatErrorExtractor) async {
    if let error = error as? EventSourceError {
        switch error {
        case .undefinedConnectionError:
            await errorCollector.collect(String(localized: "Unable to connect to the server."))
        case let .connectionError(statusCode, response):
            let message = extractor.extractError(from: response)?.localizedDescription ?? String(localized: "Connection error: \(statusCode)")
            await errorCollector.collect(message)
        case .alreadyConsumed:
            assertionFailure()
        }
        return
    }
    await errorCollector.collect(error.localizedDescription)
    logger.error("collected error: \(error.localizedDescription)")
}

func makeRemoteChunkStream(
    _ run: @Sendable @escaping (AsyncStream<ChatResponseChunk>.Continuation) async -> Void
) -> AnyAsyncSequence<ChatResponseChunk> {
    AsyncStream<ChatResponseChunk> { continuation in
        Task.detached(priority: .userInitiated) {
            await run(continuation)
            continuation.finish()
        }
    }.eraseToAnyAsyncSequence()
}

func ssePayload(from event: EventSource.EventType, collectError: @Sendable (Swift.Error) async -> Void) async -> Data? {
    switch event {
    case .open: logger.info("connection was opened.")
    case .closed: logger.info("connection was closed.")
    case let .error(error):
        logger.error("received stream error: \(error.localizedDescription)")
        await collectError(error)
    case let .event(event):
        guard let raw = event.data,
              raw.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("[DONE]") != .orderedSame
        else { return nil }
        return raw.data(using: .utf8)
    }
    return nil
}

func parseDataURL(_ text: String) -> ImageContent? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("data:") else {
        return Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters).map { ImageContent(data: $0, mimeType: nil) }
    }
    let parts = trimmed.split(separator: ",", maxSplits: 1)
    guard parts.count == 2, let decoded = Data(base64Encoded: String(parts[1]), options: .ignoreUnknownCharacters) else { return nil }
    let mimeType = parts[0]
        .replacingOccurrences(of: "data:", with: "", options: .caseInsensitive)
        .replacingOccurrences(of: ";base64", with: "", options: .caseInsensitive)
    return ImageContent(data: decoded, mimeType: mimeType.isEmpty ? nil : mimeType)
}
