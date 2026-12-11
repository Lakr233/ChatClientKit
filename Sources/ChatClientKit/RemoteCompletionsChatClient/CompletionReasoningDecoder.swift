import Foundation

public struct CompletionReasoningDecoder: Sendable {
    public let startToken: String
    public let endToken: String

    public init(startToken: String = ChatClientConstants.reasoningDecoderBegin, endToken: String = ChatClientConstants.reasoningDecoderEnd) {
        self.startToken = startToken
        self.endToken = endToken
    }

    public func extractingReasoningContent(from delta: ChatCompletionChunk.Choice.Delta) -> ChatCompletionChunk.Choice.Delta {
        guard delta.reasoning?.isEmpty != false, delta.reasoningContent?.isEmpty != false,
              let content = delta.content,
              let startRange = content.range(of: startToken),
              let endRange = content.range(of: endToken, range: startRange.upperBound ..< content.endIndex)
        else { return delta }

        let reasoning = content[startRange.upperBound ..< endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let remaining = (content[..<startRange.lowerBound] + content[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatCompletionChunk.Choice.Delta(
            content: remaining, reasoning: delta.reasoning, reasoningContent: reasoning,
            role: delta.role, toolCalls: delta.toolCalls, images: delta.images
        )
    }
}

public struct ReasoningStreamReducer: Sendable {
    public let parser: CompletionReasoningDecoder
    public var isInsideReasoningContent = false
    public var contentBuffer = ""

    public init(parser: CompletionReasoningDecoder) {
        self.parser = parser
    }

    public mutating func process(contentSegments: [String], into chunk: inout ChatCompletionChunk) {
        guard !contentSegments.isEmpty else { return }
        reduce(contentSegments, into: &chunk)
    }

    public mutating func flushRemaining() -> [ChatCompletionChunk] {
        guard !contentBuffer.isEmpty else { return [] }
        if isInsideReasoningContent {
            let remaining = contentBuffer
            contentBuffer = ""
            isInsideReasoningContent = false
            return [.single(reasoning: remaining)]
        }

        var emitted: [ChatCompletionChunk] = []
        while !contentBuffer.isEmpty {
            let pending = contentBuffer
            var response = ChatCompletionChunk(choices: [])
            reduce([], into: &response)
            if !response.choices.isEmpty {
                emitted.append(response)
                continue
            }
            let hasToken = pending.contains(parser.startToken) || pending.contains(parser.endToken)
            let text = hasToken
                ? pending.replacingOccurrences(of: parser.startToken, with: "")
                .replacingOccurrences(of: parser.endToken, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                : pending
            if !text.isEmpty {
                emitted.append(hasToken ? .single(reasoning: text) : .single(content: text))
            }
            contentBuffer = ""
        }
        return emitted
    }

    private mutating func reduce(_ content: [String], into response: inout ChatCompletionChunk) {
        let previousBuffer = contentBuffer
        var hasProcessedReasoningToken = isInsideReasoningContent
        let bufferContent = contentBuffer + content.joined()
        contentBuffer = ""

        if isInsideReasoningContent {
            if let range = bufferContent.range(of: parser.endToken) {
                isInsideReasoningContent = false
                let (reasoning, remaining) = split(bufferContent, around: range)
                response = reasoning.isEmpty ? .init(choices: []) : .single(reasoning: reasoning)
                contentBuffer = remaining
            } else {
                response = .single(reasoning: bufferContent)
            }
        } else if let range = bufferContent.range(of: parser.startToken) {
            hasProcessedReasoningToken = true
            let (before, after) = split(bufferContent, around: range)
            if let endRange = after.range(of: parser.endToken) {
                let (reasoning, remaining) = split(after, around: endRange)
                if !before.isEmpty {
                    response = .single(content: before)
                    if !reasoning.isEmpty || !remaining.isEmpty {
                        contentBuffer = "\(parser.startToken)\(reasoning)\(parser.endToken)\(remaining)"
                    }
                } else if !reasoning.isEmpty {
                    response = .single(reasoning: reasoning)
                    contentBuffer = remaining
                } else {
                    response = remaining.isEmpty ? .init(choices: []) : .single(content: remaining)
                }
            } else {
                isInsideReasoningContent = true
                if !before.isEmpty {
                    response = .single(content: before)
                    contentBuffer = after
                } else {
                    response = after.isEmpty ? .init(choices: []) : .single(reasoning: after)
                }
            }
        }

        guard !hasProcessedReasoningToken, !previousBuffer.isEmpty,
              !previousBuffer.contains(parser.startToken), !previousBuffer.contains(parser.endToken)
        else { return }

        if response.choices.isEmpty {
            response = .single(content: previousBuffer)
        } else {
            let first = response.choices[0]
            response.choices[0] = .init(
                delta: .init(
                    content: previousBuffer + (first.delta.content ?? ""),
                    reasoning: first.delta.reasoning, reasoningContent: first.delta.reasoningContent,
                    role: first.delta.role, toolCalls: first.delta.toolCalls, images: first.delta.images
                ),
                index: first.index
            )
        }
    }

    private func split(_ text: String, around range: Range<String.Index>) -> (String, String) {
        (String(text[..<range.lowerBound]).trimmingCharactersFromEnd(in: .whitespacesAndNewlines),
         String(text[range.upperBound...]).trimmingCharactersFromStart(in: .whitespacesAndNewlines))
    }
}

private extension ChatCompletionChunk {
    static func single(content: String? = nil, reasoning: String? = nil) -> Self {
        Self(choices: [.init(delta: .init(content: content, reasoningContent: reasoning))])
    }
}
