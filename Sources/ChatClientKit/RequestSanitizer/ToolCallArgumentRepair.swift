import Foundation

public enum ToolCallArgumentRepair {
    public static func normalize(messages: [ChatRequestBody.Message], using tools: [ChatRequestBody.Tool]?) -> [ChatRequestBody.Message] {
        messages.map { message in
            guard case let .assistant(content, toolCalls, reasoning) = message else { return message }
            return .assistant(content: content, toolCalls: normalize(toolCalls: toolCalls, using: tools), reasoning: reasoning)
        }
    }

    public static func normalize(request: ToolRequest, using tools: [ChatRequestBody.Tool]?) -> ToolRequest {
        ToolRequest(id: request.id, name: request.name, args: normalize(arguments: request.args, forToolNamed: request.name, using: tools), extraFields: request.extraFields)
    }

    public static func normalize(toolCalls: [ChatRequestBody.Message.ToolCall]?, using tools: [ChatRequestBody.Tool]?) -> [ChatRequestBody.Message.ToolCall]? {
        toolCalls?.map {
            .init(id: $0.id, function: .init(name: $0.function.name, arguments: normalize(arguments: $0.function.arguments, forToolNamed: $0.function.name, using: tools)), extraFields: $0.extraFields)
        }
    }

    public static func normalize(arguments: String?, forToolNamed name: String, using tools: [ChatRequestBody.Tool]?) -> String {
        let trimmed = arguments?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmed.isEmpty else { return trimmed }
        let repaired = encodeJSONObject(synthesizedArguments(for: tool(named: name, in: tools)))
        logger.debug("repaired empty tool arguments for \(name) to \(repaired)")
        return repaired
    }
}

private extension ToolCallArgumentRepair {
    static func tool(named name: String, in tools: [ChatRequestBody.Tool]?) -> ChatRequestBody.Tool? {
        tools?.first { $0.functionName.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func synthesizedArguments(for tool: ChatRequestBody.Tool?) -> [String: AnyCodingValue] {
        guard case let .function(_, _, parameters, _) = tool else { return [:] }
        return synthesizedObject(from: .object(parameters ?? [:])) ?? [:]
    }

    static func synthesizedObject(from schema: AnyCodingValue) -> [String: AnyCodingValue]? {
        guard let object = schema.objectValue else { return nil }
        if let properties = object["properties"]?.objectValue {
            let required = object["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return required.reduce(into: [:]) {
                if let prop = properties[$1] {
                    $0[$1] = defaultValue(for: prop)
                }
            }
        }
        return primaryType(in: object) == "object" ? [:] : firstCompositeBranch(in: object).flatMap(synthesizedObject)
    }

    static func defaultValue(for schema: AnyCodingValue) -> AnyCodingValue {
        guard let object = schema.objectValue else { return .string("") }
        if let const = object["const"] {
            return const
        }
        if let firstEnum = object["enum"]?.arrayValue?.first {
            return firstEnum
        }
        switch primaryType(in: object) {
        case "boolean": return .bool(false)
        case "integer": return .int(0)
        case "number": return .double(0)
        case "array": return .array([])
        case "object": return .object(synthesizedObject(from: schema) ?? [:])
        case "null": return .null(NSNull())
        default: return firstCompositeBranch(in: object).map(defaultValue) ?? .string("")
        }
    }

    static func firstCompositeBranch(in schema: [String: AnyCodingValue]) -> AnyCodingValue? {
        ["oneOf", "anyOf", "allOf"].lazy.compactMap { schema[$0]?.arrayValue?.first }.first
    }

    static func primaryType(in schema: [String: AnyCodingValue]) -> String? {
        schema["type"]?.stringValue ?? schema["type"]?.arrayValue?.compactMap(\.stringValue).first
    }

    static func encodeJSONObject(_ object: [String: AnyCodingValue]) -> String {
        (try? JSONEncoder.stableRequestEncoder.encode(object)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

private extension AnyCodingValue {
    var objectValue: [String: AnyCodingValue]? {
        if case let .object(v) = self {
            v
        } else {
            nil
        }
    }

    var arrayValue: [AnyCodingValue]? {
        if case let .array(v) = self {
            v
        } else {
            nil
        }
    }

    var stringValue: String? {
        if case let .string(v) = self {
            v
        } else {
            nil
        }
    }
}
