import Foundation

public struct ChatResponse: Sendable, Equatable {
    public var reasoning: String
    public var text: String
    public var images: [ImageContent]
    public var tools: [ToolRequest]

    public init(reasoning: String, text: String, images: [ImageContent], tools: [ToolRequest]) {
        (self.reasoning, self.text, self.images, self.tools) = (reasoning, text, images, tools)
    }

    public init(chunks: [ChatResponseChunk]) {
        (reasoning, text, images, tools) = ("", "", [], [])
        for chunk in chunks {
            switch chunk {
            case let .reasoning(string): reasoning += string
            case let .text(string): text += string
            case let .image(imageContent): images.append(imageContent)
            case let .tool(toolRequest): tools.append(toolRequest)
            }
        }
    }
}

public enum ChatResponseChunk: Sendable, Equatable {
    case reasoning(String), text(String), image(ImageContent), tool(ToolRequest)

    public var textValue: String? {
        if case let .text(v) = self {
            v
        } else {
            nil
        }
    }

    public var reasoningValue: String? {
        if case let .reasoning(v) = self {
            v
        } else {
            nil
        }
    }

    public var imageValue: ImageContent? {
        if case let .image(v) = self {
            v
        } else {
            nil
        }
    }

    public var toolValue: ToolRequest? {
        if case let .tool(v) = self {
            v
        } else {
            nil
        }
    }
}

public struct ImageContent: Sendable, Equatable {
    public let data: Data
    public let mimeType: String?
    public init(data: Data, mimeType: String? = nil) {
        self.data = data; self.mimeType = mimeType
    }
}

public struct ToolRequest: Codable, Equatable, Hashable, Sendable {
    public var id: String = UUID().uuidString
    public let name: String
    public let args: String

    /// Provider-specific fields beyond `id`, `type`, and `function` (e.g. Gemini's
    /// `extra_content.google.thought_signature`), echoed back on follow-up turns.
    /// Excluded from `Codable` so callers persisting `ToolRequest` keep their stored format.
    public var extraFields: [String: AnyCodingValue]? = nil

    private enum CodingKeys: String, CodingKey { case id, name, args }

    public init(id: String? = nil, name: String, args: String, extraFields: [String: AnyCodingValue]? = nil) {
        let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.id = trimmed.isEmpty ? UUID().uuidString : trimmed
        self.name = name
        self.args = args
        self.extraFields = (extraFields?.isEmpty ?? true) ? nil : extraFields
    }
}
