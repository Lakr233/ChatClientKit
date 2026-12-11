import Foundation

public protocol ChatService: AnyObject, Sendable {
    var errorCollector: ErrorCollector { get }
    func chat(body: ChatRequestBody) async throws -> ChatResponse
    func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk>
    func streamingChat(body: ChatRequestBody, onToolDelta: (@Sendable (ToolRequest) -> Void)?) async throws -> AnyAsyncSequence<ChatResponseChunk>
}

public extension ChatService {
    var collectedErrors: String? {
        MainActor.isolated { errorCollector.getError() }
    }

    func setCollectedErrors(_ error: String?) async {
        await errorCollector.collect(error)
    }

    func chat(body: ChatRequestBody) async throws -> ChatResponse {
        try await ChatResponse(chunks: chatChunks(body: body))
    }

    func chat(_ request: some ChatRequestConvertible) async throws -> ChatResponse {
        try await chat(body: request.asChatRequestBody())
    }

    func chatChunks(_ request: some ChatRequestConvertible) async throws -> [ChatResponseChunk] {
        try await chatChunks(body: request.asChatRequestBody())
    }

    func chatChunks(@ChatRequestBuilder _ builder: @Sendable () -> [ChatRequest.BuildComponent]) async throws -> [ChatResponseChunk] {
        try await chatChunks(ChatRequest(builder))
    }

    func streamingChat(@ChatRequestBuilder _ builder: @Sendable () -> [ChatRequest.BuildComponent]) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        try await streamingChat(ChatRequest(builder))
    }

    func streamingChat(_ request: some ChatRequestConvertible) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        try await streamingChat(body: request.asChatRequestBody())
    }

    func streamingChat(body: ChatRequestBody, onToolDelta _: (@Sendable (ToolRequest) -> Void)?) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        try await streamingChat(body: body)
    }

    func chatChunks(body: ChatRequestBody) async throws -> [ChatResponseChunk] {
        var chunks: [ChatResponseChunk] = []
        for try await chunk in try await streamingChat(body: body) {
            chunks.append(chunk)
        }
        return chunks
    }
}

@MainActor
public class ErrorCollector {
    var error: String?
    public init() {}
    public func collect(_ error: String?) {
        self.error = error
    }

    public func getError() -> String? {
        error
    }

    public func clear() {
        error = nil
    }
}

public nonisolated extension ErrorCollector {
    static func new() -> ErrorCollector {
        MainActor.isolated { .init() }
    }
}

public nonisolated enum ChatClientConstants {
    public nonisolated(unsafe) static var additionalTerminatingTokens = ["<end_of_turn>"]
    public static let reasoningDecoderBegin: String = "<think>"
    public static let reasoningDecoderEnd: String = "</think>"
}

public struct AnyAsyncSequence<Element>: AsyncSequence, @unchecked Sendable {
    let source: () -> AnyAsyncIterator

    public struct AnyAsyncIterator: AsyncIteratorProtocol {
        let nextSource: () async throws -> Element?
        public init<I>(_ iterator: I) where I: AsyncIteratorProtocol, I.Element == Element {
            var iter = iterator
            nextSource = { try await iter.next() }
        }

        public func next() async throws -> Element? {
            try await nextSource()
        }
    }

    public init<S>(_ sequence: S) where S: AsyncSequence, S.Element == Element {
        source = { AnyAsyncIterator(sequence.makeAsyncIterator()) }
    }

    public func makeAsyncIterator() -> AnyAsyncIterator {
        source()
    }
}

extension AsyncSequence {
    func eraseToAnyAsyncSequence() -> AnyAsyncSequence<Element> {
        .init(self)
    }
}
