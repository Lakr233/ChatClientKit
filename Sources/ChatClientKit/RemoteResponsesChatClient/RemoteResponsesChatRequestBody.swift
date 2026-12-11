import Foundation

struct ResponsesRequestBody: Encodable {
    var model: String?
    let input: [InputItem]
    let instructions: String?, stream: Bool?, temperature: Double?, maxOutputTokens: Int?
    let tools: [Tool]?, toolChoice: ToolChoice?

    enum CodingKeys: String, CodingKey {
        case model, input, instructions, stream, temperature, tools
        case maxOutputTokens = "max_output_tokens", toolChoice = "tool_choice"
    }

    /// Responses API `tool_choice`: modes stay bare strings, a specific function uses the flat object form.
    enum ToolChoice: Encodable {
        case mode(String), function(name: String)

        init(_ choice: ChatRequestBody.ToolChoice) {
            switch choice {
            case .auto: self = .mode("auto")
            case .required: self = .mode("required")
            case let .function(name): self = .function(name: name)
            }
        }

        private enum RootKey: CodingKey { case type, name }

        func encode(to encoder: any Encoder) throws {
            switch self {
            case let .mode(value):
                var container = encoder.singleValueContainer()
                try container.encode(value)
            case let .function(name):
                var container = encoder.container(keyedBy: RootKey.self)
                try container.encode("function", forKey: .type)
                try container.encode(name, forKey: .name)
            }
        }
    }

    struct Tool: Encodable {
        let type = "function"
        let name: String, description: String?, parameters: [String: AnyCodingValue]?, strict: Bool?

        init(_ tool: ChatRequestBody.Tool) {
            switch tool {
            case let .function(name, description, parameters, strict):
                self.name = name
                self.description = description
                self.parameters = parameters
                self.strict = strict
            }
        }
    }

    struct InputItem: Encodable {
        let type: String
        var id: String?, role: String?, content: [ContentPart]?
        var callID: String?, name: String?, arguments: String?, output: String?

        enum CodingKeys: String, CodingKey {
            case id, type, role, content, name, arguments, output
            case callID = "call_id"
        }
    }

    struct ContentPart: Encodable {
        struct Audio: Encodable { let data: String, format: String }

        let type: String
        var text: String?, annotations: [String]?
        // Unlike Chat Completions, Responses API takes `image_url` as a flat string next to `detail`.
        var imageURL: String?, detail: ChatRequestBody.Message.ContentPart.ImageDetail?
        var inputAudio: Audio?

        enum CodingKeys: String, CodingKey {
            case type, text, annotations, detail
            case imageURL = "image_url", inputAudio = "input_audio"
        }
    }
}

struct ResponsesRequestTransformer {
    func makeRequestBody(from chatBody: ChatRequestBody, model: String, stream: Bool) -> ResponsesRequestBody {
        var instructionsChunks: [String] = []
        var inputItems: [ResponsesRequestBody.InputItem] = []

        for message in chatBody.messages {
            switch message {
            case let .system(content, _), let .developer(content, _):
                instructionsChunks.append(flattenTextContent(content))
            case let .user(content, _):
                let parts = mapUserContent(content)
                if !parts.isEmpty {
                    inputItems.append(.init(type: "message", role: "user", content: parts))
                }
            case let .assistant(content, toolCalls, _):
                if let parts = mapAssistantContent(content) {
                    inputItems.append(.init(type: "message", role: "assistant", content: parts))
                }
                for call in toolCalls ?? [] {
                    inputItems.append(.init(
                        type: "function_call", id: makeResponsesItemID(prefix: "fc", callID: call.id),
                        callID: call.id, name: call.function.name, arguments: call.function.arguments
                    ))
                }
            case let .tool(content, toolCallID):
                inputItems.append(.init(
                    type: "function_call_output", id: makeResponsesItemID(prefix: "fco", callID: toolCallID),
                    callID: toolCallID, output: flattenTextContent(content)
                ))
            }
        }

        let instructions = instructionsChunks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        return ResponsesRequestBody(
            model: model, input: inputItems, instructions: instructions.isEmpty ? nil : instructions,
            stream: stream, temperature: chatBody.temperature, maxOutputTokens: chatBody.maxCompletionTokens,
            tools: chatBody.tools?.map(ResponsesRequestBody.Tool.init),
            toolChoice: chatBody.toolChoice.map(ResponsesRequestBody.ToolChoice.init)
        )
    }

    private func makeResponsesItemID(prefix: String, callID: String) -> String {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in callID.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return "\(prefix)_\(String(hash, radix: 16))"
    }

    private func flattenTextContent(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
        switch content {
        case let .text(text): text
        case let .parts(parts): parts.joined(separator: "\n")
        }
    }

    private func mapAssistantContent(_ content: ChatRequestBody.Message.MessageContent<String, [String]>?) -> [ResponsesRequestBody.ContentPart]? {
        guard let content else { return nil }
        let texts = switch content {
        case let .text(text): text.isEmpty ? [] : [text]
        case let .parts(parts): parts.filter { !$0.isEmpty }
        }
        return texts.isEmpty ? nil : texts.map { .init(type: "output_text", text: $0, annotations: []) }
    }

    private func mapUserContent(_ content: ChatRequestBody.Message.MessageContent<String, [ChatRequestBody.Message.ContentPart]>) -> [ResponsesRequestBody.ContentPart] {
        switch content {
        case let .text(text):
            text.isEmpty ? [] : [.init(type: "input_text", text: text)]
        case let .parts(parts):
            parts.compactMap { part in
                switch part {
                case let .text(text): text.isEmpty ? nil : .init(type: "input_text", text: text)
                case let .imageURL(url, detail): .init(type: "input_image", imageURL: url.absoluteString, detail: detail ?? .auto)
                case let .audioBase64(data, format): data.isEmpty ? nil : .init(type: "input_audio", inputAudio: .init(data: data, format: format))
                }
            }
        }
    }
}
