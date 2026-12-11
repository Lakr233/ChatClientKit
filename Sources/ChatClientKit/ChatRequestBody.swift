import Foundation

public extension CodingUserInfoKey {
    /// Set to `true` on an encoder to emit assistant reasoning as `reasoning_content`.
    static let preservesReasoningContent = CodingUserInfoKey(rawValue: "preservesReasoningContent")!
}

public typealias ToolDefinition = ChatRequestBody.Tool

public protocol ChatRequestConvertible { func asChatRequestBody() throws -> ChatRequestBody }

public extension ChatRequestConvertible {
    func encodedBody(using encoder: JSONEncoder = JSONEncoder()) throws -> Data {
        try encoder.encode(asChatRequestBody())
    }
}

public struct ChatRequestBody: Sendable, Encodable, ChatRequestConvertible {
    public var model: String?
    public var messages: [Message]
    public var maxCompletionTokens: Int?
    public var stream: Bool?
    public var temperature: Double?
    public var tools: [Tool]?
    public var toolChoice: ToolChoice?
    /// Client-side switch, never serialized itself: when true, assistant turns carry stored
    /// reasoning back as `reasoning_content`. Off by default because some providers (DeepSeek)
    /// reject echoed reasoning, while preserved-thinking models (Kimi K-series) require it.
    public var preservesReasoningContent: Bool = false

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, temperature, tools
        case maxCompletionTokens = "max_completion_tokens", toolChoice = "tool_choice"
    }

    public init(
        model: String? = nil, messages: [Message] = [], maxCompletionTokens: Int? = nil,
        stream: Bool? = nil, temperature: Double? = nil, tools: [Tool]? = nil, toolChoice: ToolChoice? = nil
    ) {
        self.model = model
        self.messages = messages
        self.maxCompletionTokens = maxCompletionTokens
        self.stream = stream
        self.temperature = temperature
        self.tools = tools
        self.toolChoice = toolChoice
    }

    public func asChatRequestBody() -> ChatRequestBody {
        self
    }

    public func mergingAdjacentAssistantMessages() -> ChatRequestBody {
        var copy = self
        copy.messages = ChatRequest.mergeAssistantMessages(messages)
        return copy
    }

    func selectedTools() throws -> [Tool] {
        let tools = tools ?? []
        switch toolChoice {
        case .auto, nil: return tools
        case .required:
            guard !tools.isEmpty else { throw toolChoiceError(String(localized: "A required tool choice needs at least one tool.")) }
            return tools
        case let .function(selectedName):
            guard let selected = tools.first(where: { $0.functionName == selectedName }) else {
                let key: String.LocalizationValue = "The selected tool '\(selectedName)' is not available."
                throw toolChoiceError(String(localized: key))
            }
            return [selected]
        }
    }

    var toolChoiceDirective: String? {
        switch toolChoice {
        case .required: "Call one of the available tools before answering the user."
        case let .function(name): "Call the \(name) tool. Do not answer the user directly."
        case .auto, nil: nil
        }
    }

    private func toolChoiceError(_ description: String) -> NSError {
        NSError(domain: "ChatClientKit.ToolChoice", code: -1, userInfo: [NSLocalizedDescriptionKey: description])
    }

    public enum ToolChoice: Sendable, Equatable, Encodable {
        case auto, required, function(name: String)

        private struct FunctionChoice: Encodable {
            struct Name: Encodable { let name: String }
            let type = "function", function: Name
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .auto: try container.encode("auto")
            case .required: try container.encode("required")
            case let .function(name): try container.encode(FunctionChoice(function: .init(name: name)))
            }
        }
    }

    public enum Message: Sendable, Encodable {
        case assistant(content: MessageContent<String, [String]>? = nil, toolCalls: [ToolCall]? = nil, reasoning: String? = nil)
        case developer(content: MessageContent<String, [String]>, name: String? = nil)
        case system(content: MessageContent<String, [String]>, name: String? = nil)
        case tool(content: MessageContent<String, [String]>, toolCallID: String)
        case user(content: MessageContent<String, [ContentPart]>, name: String? = nil)

        var role: String {
            switch self {
            case .assistant: "assistant"
            case .developer: "developer"
            case .system: "system"
            case .tool: "tool"
            case .user: "user"
            }
        }

        enum RootKey: String, CodingKey {
            case content, name, role
            case reasoningContent = "reasoning_content", toolCallID = "tool_call_id", toolCalls = "tool_calls"
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: RootKey.self)
            try container.encode(role, forKey: .role)
            switch self {
            case let .assistant(content, toolCalls, reasoning):
                // Reasoning is omitted by default: the OpenAI chat-completions schema rejects it
                // and providers like DeepSeek fail on echoed reasoning. Preserved-thinking models
                // (Kimi K-series) opt in via `preservesReasoningContent` through encoder userInfo.
                try container.encodeIfPresent(content, forKey: .content)
                try container.encodeIfPresent(toolCalls, forKey: .toolCalls)
                if encoder.userInfo[.preservesReasoningContent] as? Bool == true, let reasoning, !reasoning.isEmpty {
                    try container.encode(reasoning, forKey: .reasoningContent)
                }
            case let .developer(content, name), let .system(content, name):
                try container.encode(content, forKey: .content)
                try container.encodeIfPresent(name, forKey: .name)
            case let .tool(content, toolCallID):
                try container.encode(content, forKey: .content)
                try container.encode(toolCallID, forKey: .toolCallID)
            case let .user(content, name):
                try container.encode(content, forKey: .content)
                try container.encodeIfPresent(name, forKey: .name)
            }
        }

        public enum MessageContent<SingleType: Encodable, PartsType: Encodable>: @unchecked Sendable, Encodable {
            case text(SingleType), parts(PartsType)
            public func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case let .text(single): try container.encode(single)
                case let .parts(parts): try container.encode(parts)
                }
            }
        }

        public enum ContentPart: Sendable, Encodable {
            case text(String)
            case imageURL(URL, detail: ImageDetail? = nil)
            case audioBase64(String, format: String)

            public enum ImageDetail: String, Sendable, Encodable { case auto, low, high }
            enum RootKey: String, CodingKey { case type, text, imageURL = "image_url", audio = "input_audio" }
            private struct ImagePayload: Encodable { let url: URL; let detail: ImageDetail? }
            private struct AudioPayload: Encodable { let data: String; let format: String }

            public func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: RootKey.self)
                switch self {
                case let .text(text):
                    try container.encode("text", forKey: .type)
                    try container.encode(text, forKey: .text)
                case let .imageURL(url, detail):
                    try container.encode("image_url", forKey: .type)
                    try container.encode(ImagePayload(url: url, detail: detail), forKey: .imageURL)
                case let .audioBase64(data, format):
                    try container.encode("input_audio", forKey: .type)
                    try container.encode(AudioPayload(data: data, format: format), forKey: .audio)
                }
            }
        }

        public struct ToolCall: Sendable, Encodable {
            public let id: String
            public let type = "function"
            public let function: Function
            /// Provider-specific fields received with the call (see `ToolRequest.extraFields`),
            /// encoded next to standard keys. Nil leaves only `id`, `type`, `function`.
            public let extraFields: [String: AnyCodingValue]?

            public struct Function: Sendable, Encodable {
                public let name: String
                public let arguments: String?
                public init(name: String, arguments: String? = nil) {
                    self.name = name; self.arguments = arguments
                }
            }

            public init(id: String, function: Function, extraFields: [String: AnyCodingValue]? = nil) {
                self.id = id
                self.function = function
                self.extraFields = (extraFields?.isEmpty ?? true) ? nil : extraFields
            }

            public func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: ToolCallFieldKey.self)
                try container.encode(id, forKey: .init("id"))
                try container.encode(type, forKey: .init("type"))
                try container.encode(function, forKey: .init("function"))
                guard let extraFields else { return }
                for key in extraFields.keys.sorted() where !ToolCallFieldKey.standardFields.contains(key) {
                    try container.encode(extraFields[key]!, forKey: .init(key))
                }
            }
        }
    }

    public enum Tool: Sendable, Encodable {
        case function(name: String, description: String?, parameters: [String: AnyCodingValue]?, strict: Bool?)

        private struct Encoded: Encodable {
            struct Payload: Encodable { let name: String; let description: String?; let parameters: [String: AnyCodingValue]?; let strict: Bool? }
            let type = "function", function: Payload
        }

        var functionName: String {
            switch self { case let .function(name, _, _, _): name }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .function(name, description, parameters, strict):
                try container.encode(Encoded(function: .init(name: name, description: description, parameters: parameters, strict: strict)))
            }
        }
    }
}

extension ChatRequestBody.Message.MessageContent where SingleType == String, PartsType == [String] {
    var flattenedText: String {
        switch self {
        case let .text(text): text
        case let .parts(parts): parts.joined(separator: "\n")
        }
    }
}
