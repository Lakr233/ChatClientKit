import Foundation

public protocol RequestSanitizing: Sendable { func sanitize(_ body: ChatRequestBody) -> ChatRequestBody }

public struct EmptyRequestSanitizer: RequestSanitizing {
    public init() {}
    public func sanitize(_ body: ChatRequestBody) -> ChatRequestBody {
        body
    }
}

public enum DefaultMessageSanitizerConfiguration {
    public nonisolated(unsafe) static var placeholderText = "." // keep this dot
}

struct RequestSanitizer: RequestSanitizing {
    func sanitize(_ body: ChatRequestBody) -> ChatRequestBody {
        var sanitized = body
        sanitized.tools = Self.normalizeToolStrictness(body.tools)
        sanitized.messages = ToolCallArgumentRepair.normalize(
            messages: Self.ensureToolResponses(Self.mergeSystemMessages(body.messages)),
            using: sanitized.tools
        )
        return sanitized
    }

    private static func normalizeToolStrictness(_ tools: [ChatRequestBody.Tool]?) -> [ChatRequestBody.Tool]? {
        guard let tools, tools.contains(where: {
            if case let .function(_, _, _, strict) = $0 {
                strict == true
            } else {
                false
            }
        }) else { return tools }
        return tools.map { switch $0 { case let .function(n, d, p, _): .function(name: n, description: d, parameters: p, strict: true) } }
    }

    private static func mergeSystemMessages(_ messages: [ChatRequestBody.Message]) -> [ChatRequestBody.Message] {
        var segments: [String] = [], others: [ChatRequestBody.Message] = []
        var systemName: String?
        var hasSystem = false

        for message in messages {
            if case let .system(content, name) = message {
                hasSystem = true
                let trimmed = content.flattenedText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    segments.append(trimmed)
                }
                if systemName == nil {
                    systemName = name
                }
            } else {
                others.append(message)
            }
        }

        guard hasSystem else { return messages }
        guard !segments.isEmpty else { return others }
        return [.system(content: .text(segments.joined(separator: "\n\n")), name: systemName)] + others
    }

    private static func ensureToolResponses(_ messages: [ChatRequestBody.Message]) -> [ChatRequestBody.Message] {
        let existingIDs = Set(messages.compactMap {
            if case let .tool(_, id) = $0 {
                id
            } else {
                nil
            }
        })
        var insertedIDs: Set<String> = []
        var result: [ChatRequestBody.Message] = []
        result.reserveCapacity(messages.count + 2)

        for message in messages {
            result.append(message)
            guard case let .assistant(_, toolCalls?, _) = message else { continue }
            for call in toolCalls where !existingIDs.contains(call.id) && insertedIDs.insert(call.id).inserted {
                result.append(.tool(content: .text(DefaultMessageSanitizerConfiguration.placeholderText), toolCallID: call.id))
            }
        }
        return result
    }
}
