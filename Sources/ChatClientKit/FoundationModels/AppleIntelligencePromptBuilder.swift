internal import FoundationModels
import Foundation

public enum AppleIntelligencePromptBuilder {
    enum HistoryEntry: Equatable {
        struct ToolCall: Equatable { let id, name, arguments: String }
        case prompt(String), response(String), toolCalls([ToolCall]), toolOutput(id: String, toolName: String, text: String)
    }

    static let continuationPrompt = "Continue the conversation helpfully."

    public static func makeInstructions(persona: String, messages: [ChatRequestBody.Message], additionalDirectives: [String]) -> String {
        let supplemental = messages.compactMap { message -> String? in
            switch message {
            case let .system(content, _), let .developer(content, _): plainText(content)
            default: nil
            }
        }
        return ([persona] + supplemental + additionalDirectives).compactMap(\.nonEmptyTrimmed).joined(separator: "\n\n")
    }

    /// Sends the latest user message verbatim; a role label makes the on-device model narrate it as a log.
    public static func makePrompt(from messages: [ChatRequestBody.Message]) -> String {
        latestUser(in: messages)?.text ?? continuationPrompt
    }

    /// Earlier turns and this turn's tool calls/outputs in source order.
    static func makeHistory(from messages: [ChatRequestBody.Message]) -> [HistoryEntry] {
        let promptIndex = latestUser(in: messages)?.index
        var toolNames: [String: String] = [:], entries: [HistoryEntry] = []
        for (index, message) in messages.enumerated() where index != promptIndex {
            switch message {
            case .system, .developer: continue
            case let .user(content, _): if let text = userText(content).nonEmptyTrimmed {
                    entries.append(.prompt(text))
                }
            case let .assistant(content, toolCalls, _):
                if let text = content.flatMap({ plainText($0).nonEmptyTrimmed }) {
                    entries.append(.response(text))
                }
                if let toolCalls, !toolCalls.isEmpty {
                    for call in toolCalls {
                        toolNames[call.id] = call.function.name
                    }
                    entries.append(.toolCalls(toolCalls.map { .init(id: $0.id, name: $0.function.name, arguments: $0.function.arguments ?? "{}") }))
                }
            case let .tool(content, toolCallID): if let text = plainText(content).nonEmptyTrimmed {
                    entries.append(.toolOutput(id: toolCallID, toolName: toolNames[toolCallID] ?? "tool", text: text))
                }
            }
        }
        return entries
    }

    @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    static func makeTranscript(instructions: String, tools: [any Tool], history: [HistoryEntry]) -> Transcript {
        let segments: (String) -> [Transcript.Segment] = { $0.isEmpty ? [] : [.text(.init(content: $0))] }
        let header: Transcript.Entry = .instructions(.init(segments: segments(instructions), toolDefinitions: tools.map { .init(tool: $0) }))
        return Transcript(entries: [header] + history.map { entry in
            switch entry {
            case let .prompt(text): .prompt(.init(segments: segments(text)))
            case let .response(text): .response(.init(assetIDs: [], segments: segments(text)))
            case let .toolCalls(calls): .toolCalls(.init(calls.map { .init(id: $0.id, toolName: $0.name, arguments: (try? GeneratedContent(json: $0.arguments)) ?? GeneratedContent($0.arguments)) }))
            case let .toolOutput(id, toolName, text): .toolOutput(.init(id: id, toolName: toolName, segments: segments(text)))
            }
        })
    }

    private static func latestUser(in messages: [ChatRequestBody.Message]) -> (index: Int, text: String)? {
        messages.indices.reversed().lazy.compactMap { index in
            if case let .user(content, _) = messages[index], let text = userText(content).nonEmptyTrimmed {
                (index, text)
            } else {
                nil
            }
        }.first
    }

    private static func plainText(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
        switch content {
        case let .text(text): text
        case let .parts(parts): parts.joined(separator: " ")
        }
    }

    private static func userText(_ content: ChatRequestBody.Message.MessageContent<String, [ChatRequestBody.Message.ContentPart]>) -> String {
        switch content {
        case let .text(text): text
        case let .parts(parts): parts.compactMap {
                if case let .text(text) = $0 {
                    text
                } else {
                    nil
                }
            }.joined(separator: " ")
        }
    }
}

private extension String {
    var nonEmptyTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
