internal import CryptoKit
import Foundation

public struct ChatRequest: Sendable, ChatRequestConvertible {
    public typealias BuildComponent = @Sendable (inout ChatRequest) -> Void
    public typealias Message = ChatRequestBody.Message
    public typealias MessageContent = ChatRequestBody.Message.MessageContent
    public typealias ContentPart = ChatRequestBody.Message.ContentPart
    public typealias Tool = ChatRequestBody.Tool

    public var model: String?
    public var messages: [Message]
    public var maxCompletionTokens: Int?
    public var stream: Bool?
    public var temperature: Double?
    public var tools: [Tool]?

    public init(
        model: String? = nil, messages: [Message], maxCompletionTokens: Int? = nil,
        stream: Bool? = nil, temperature: Double? = nil, tools: [Tool]? = nil
    ) {
        self.model = model
        self.messages = messages
        self.maxCompletionTokens = maxCompletionTokens
        self.stream = stream
        self.temperature = temperature
        self.tools = tools
    }

    public init(
        model: String? = nil, maxCompletionTokens: Int? = nil, stream: Bool? = nil,
        temperature: Double? = nil, tools: [Tool]? = nil,
        @ChatMessageBuilder messages: @Sendable () -> [Message]
    ) {
        self.init(model: model, messages: messages(), maxCompletionTokens: maxCompletionTokens, stream: stream, temperature: temperature, tools: tools)
    }

    public init(@ChatRequestBuilder _ content: @Sendable () -> [BuildComponent]) {
        self.init(messages: [])
        apply(content())
    }

    public var cacheIdentifier: CacheIdentifier {
        CacheIdentifier(request: self)
    }

    public mutating func apply(_ components: [BuildComponent]) {
        for component in components {
            component(&self)
        }
    }

    public func asChatRequestBody() throws -> ChatRequestBody {
        ChatRequestBody(
            model: Self.trimmed(model), messages: Self.mergeAssistantMessages(messages).map(Self.normalizeMessage),
            maxCompletionTokens: maxCompletionTokens, stream: stream, temperature: temperature, tools: tools.map(Self.normalizeTools)
        )
    }

    public struct CacheIdentifier: Sendable, Hashable {
        public let rawValue: String
        init(request: ChatRequest) {
            rawValue = (try? JSONEncoder.stableRequestEncoder.encode(request.asChatRequestBody()))
                .map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""
        }
    }

    /// Merge adjacent assistant messages so the upstream API receives a single, coherent turn.
    public static func mergeAssistantMessages(_ messages: [Message]) -> [Message] {
        var result: [Message] = []
        result.reserveCapacity(messages.count)
        for message in messages {
            if case let .assistant(rhsContent, rhsCalls, rhsReasoning) = message,
               case let .assistant(lhsContent, lhsCalls, lhsReasoning)? = result.last
            {
                let calls = rhsCalls.flatMap { $0.isEmpty ? nil : (lhsCalls ?? []) + $0 } ?? lhsCalls
                let reasoning: String? = if let rhs = rhsReasoning, trimmed(rhs) != nil {
                    lhsReasoning.flatMap { $0.isEmpty ? nil : "\($0)\n\(rhs)" } ?? rhs
                } else {
                    lhsReasoning
                }
                result[result.endIndex - 1] = .assistant(content: mergeAssistantContent(lhsContent, rhsContent), toolCalls: calls, reasoning: reasoning)
            } else {
                result.append(message)
            }
        }
        return result
    }

    public static func model(_ value: String) -> BuildComponent {
        { $0.model = value }
    }

    public static func messages(@ChatMessageBuilder _ builder: @Sendable @escaping () -> [Message]) -> BuildComponent {
        { $0.messages = builder() }
    }

    public static func appendMessages(@ChatMessageBuilder _ builder: @Sendable @escaping () -> [Message]) -> BuildComponent {
        { $0.messages.append(contentsOf: builder()) }
    }

    public static func message(_ message: Message) -> BuildComponent {
        { $0.messages.append(message) }
    }

    public static func maxCompletionTokens(_ value: Int?) -> BuildComponent {
        { $0.maxCompletionTokens = value }
    }

    public static func stream(_ value: Bool?) -> BuildComponent {
        { $0.stream = value }
    }

    public static func temperature(_ value: Double?) -> BuildComponent {
        { $0.temperature = value }
    }

    public static func tools(_ value: [Tool]?) -> BuildComponent {
        { $0.tools = value }
    }

    public static func system(_ text: String, name: String? = nil) -> BuildComponent {
        message(.system(content: .text(text), name: name))
    }

    public static func developer(_ text: String, name: String? = nil) -> BuildComponent {
        message(.developer(content: .text(text), name: name))
    }

    public static func assistant(_ text: String) -> BuildComponent {
        message(.assistant(content: .text(text)))
    }

    public static func assistant(content: MessageContent<String, [String]>?, toolCalls: [Message.ToolCall]? = nil, reasoning: String? = nil) -> BuildComponent {
        message(.assistant(content: content, toolCalls: toolCalls, reasoning: reasoning))
    }

    public static func user(_ text: String, name: String? = nil) -> BuildComponent {
        message(.user(content: .text(text), name: name))
    }

    public static func user(parts: [ContentPart], name: String? = nil) -> BuildComponent {
        message(.user(content: .parts(parts), name: name))
    }

    public static func tool(_ content: MessageContent<String, [String]>, toolCallID: String) -> BuildComponent {
        message(.tool(content: content, toolCallID: toolCallID))
    }

    static func normalizeToolCalls(_ toolCalls: [Message.ToolCall]?) -> [Message.ToolCall]? {
        guard let toolCalls, !toolCalls.isEmpty else { return nil }
        return toolCalls.map {
            Message.ToolCall(
                id: trimmed($0.id) ?? $0.id,
                function: .init(name: trimmed($0.function.name) ?? $0.function.name, arguments: trimmed($0.function.arguments)),
                extraFields: $0.extraFields
            )
        }.sorted { $0.id < $1.id }
    }

    private static func normalizeMessage(_ message: Message) -> Message {
        switch message {
        case let .assistant(content, toolCalls, reasoning):
            .assistant(content: normalizeAssistantContent(content), toolCalls: normalizeToolCalls(toolCalls), reasoning: trimmed(reasoning))
        case let .developer(content, name): .developer(content: normalizeTextContent(content), name: trimmed(name))
        case let .system(content, name): .system(content: normalizeTextContent(content), name: trimmed(name))
        case let .tool(content, toolCallID): .tool(content: normalizeTextContent(content), toolCallID: trimmed(toolCallID) ?? toolCallID)
        case let .user(content, name): .user(content: normalizeUserContent(content), name: trimmed(name))
        }
    }

    private static func normalizeAssistantContent(_ content: MessageContent<String, [String]>?) -> MessageContent<String, [String]>? {
        switch content.map(normalizeTextContent) {
        case .text("")?, .parts([])?, nil: nil
        case let normalized: normalized
        }
    }

    private static func normalizeTextContent(_ content: MessageContent<String, [String]>) -> MessageContent<String, [String]> {
        switch content {
        case let .text(text): .text(trimmed(text) ?? "")
        case let .parts(parts): .parts(parts.compactMap(trimmed))
        }
    }

    private static func normalizeUserContent(_ content: MessageContent<String, [ContentPart]>) -> MessageContent<String, [ContentPart]> {
        switch content {
        case let .text(text): .text(trimmed(text) ?? "")
        case let .parts(parts):
            .parts(parts.compactMap {
                switch $0 {
                case let .text(text): trimmed(text).map(ContentPart.text)
                case let .imageURL(url, detail): .imageURL(url, detail: detail)
                case let .audioBase64(data, format): trimmed(data).map { .audioBase64($0, format: format) }
                }
            })
        }
    }

    private static func normalizeTools(_ tools: [Tool]) -> [Tool] {
        tools.sorted { $0.functionName < $1.functionName }.map {
            switch $0 { case let .function(n, d, p, s): .function(name: trimmed(n) ?? n, description: trimmed(d), parameters: p, strict: s) }
        }
    }

    private static func mergeAssistantContent(_ lhs: MessageContent<String, [String]>?, _ rhs: MessageContent<String, [String]>?) -> MessageContent<String, [String]>? {
        guard let rhs else { return lhs }
        guard let lhs else { return rhs }
        if case let (.parts(l), .parts(r)) = (lhs, rhs) {
            return .parts(l + r)
        }
        return .text([lhs.flattenedText, rhs.flattenedText].filter { !$0.isEmpty }.joined(separator: "\n\n"))
    }

    private static func trimmed(_ value: String?) -> String? {
        value.flatMap { let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
    }
}

@resultBuilder
public enum ChatMessageBuilder {
    public static func buildBlock(_ components: [ChatRequest.Message]...) -> [ChatRequest.Message] {
        components.flatMap(\.self)
    }

    public static func buildExpression(_ expression: ChatRequest.Message) -> [ChatRequest.Message] {
        [expression]
    }

    public static func buildExpression(_ expression: [ChatRequest.Message]) -> [ChatRequest.Message] {
        expression
    }

    public static func buildOptional(_ component: [ChatRequest.Message]?) -> [ChatRequest.Message] {
        component ?? []
    }

    public static func buildEither(first component: [ChatRequest.Message]) -> [ChatRequest.Message] {
        component
    }

    public static func buildEither(second component: [ChatRequest.Message]) -> [ChatRequest.Message] {
        component
    }

    public static func buildArray(_ components: [[ChatRequest.Message]]) -> [ChatRequest.Message] {
        components.flatMap(\.self)
    }

    public static func buildLimitedAvailability(_ component: [ChatRequest.Message]) -> [ChatRequest.Message] {
        component
    }
}

@resultBuilder
public enum ChatRequestBuilder {
    public static func buildBlock(_ components: [ChatRequest.BuildComponent]...) -> [ChatRequest.BuildComponent] {
        components.flatMap(\.self)
    }

    public static func buildExpression(_ expression: @escaping ChatRequest.BuildComponent) -> [ChatRequest.BuildComponent] {
        [expression]
    }

    public static func buildExpression(_ expression: [ChatRequest.BuildComponent]) -> [ChatRequest.BuildComponent] {
        expression
    }

    public static func buildOptional(_ component: [ChatRequest.BuildComponent]?) -> [ChatRequest.BuildComponent] {
        component ?? []
    }

    public static func buildEither(first component: [ChatRequest.BuildComponent]) -> [ChatRequest.BuildComponent] {
        component
    }

    public static func buildEither(second component: [ChatRequest.BuildComponent]) -> [ChatRequest.BuildComponent] {
        component
    }

    public static func buildArray(_ components: [[ChatRequest.BuildComponent]]) -> [ChatRequest.BuildComponent] {
        components.flatMap(\.self)
    }

    public static func buildLimitedAvailability(_ component: [ChatRequest.BuildComponent]) -> [ChatRequest.BuildComponent] {
        component
    }
}
