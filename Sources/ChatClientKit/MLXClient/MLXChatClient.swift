internal import CoreImage
internal import ImageIO
@preconcurrency internal import MLXLMCommon
import Foundation

@available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
public class MLXChatClient: ChatService, @unchecked Sendable {
    let modelConfiguration: ModelConfiguration
    let coordinator: MLXModelCoordinator
    let preferredKind: MLXModelKind

    public let errorCollector = ErrorCollector.new()

    public init(url: URL, preferredKind: MLXModelKind = .llm) {
        modelConfiguration = .init(directory: url, toolCallFormat: MLXToolCallFormatDetector.detect(in: url))
        self.preferredKind = preferredKind
        coordinator = MLXModelCoordinator.shared
    }

    init(url: URL, preferredKind: MLXModelKind = .llm, coordinator: MLXModelCoordinator) {
        modelConfiguration = .init(directory: url, toolCallFormat: MLXToolCallFormatDetector.detect(in: url))
        self.preferredKind = preferredKind
        self.coordinator = coordinator
    }

    public func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        var resolvedBody = RequestSanitizer().sanitize(body.mergingAdjacentAssistantMessages())
        resolvedBody.stream = true
        logger.info("starting streaming chat completion request with \(resolvedBody.messages.count) messages, max tokens: \(resolvedBody.maxCompletionTokens ?? 4096)")
        let token = MLXChatClientQueue.shared.acquire()
        do {
            return try await streamingChatCompletionRequestExecute(body: resolvedBody, token: token)
        } catch {
            logger.error("streaming request failed: \(error.localizedDescription)")
            MLXChatClientQueue.shared.release(token: token)
            throw error
        }
    }

    func userInput(body: ChatRequestBody) throws -> UserInput {
        var messages: [Chat.Message] = []
        var toolNamesByCallID: [String: String] = [:]

        for message in body.messages {
            switch message {
            case let .assistant(content, toolCalls, _):
                let calls: [MLXLMCommon.ToolCall]? = toolCalls.flatMap { calls -> [MLXLMCommon.ToolCall]? in
                    calls.isEmpty ? nil : calls.map { call -> MLXLMCommon.ToolCall in
                        toolNamesByCallID[call.id] = call.function.name
                        let args = decodedToolArguments(call.function.arguments)
                        return MLXLMCommon.ToolCall(function: .init(name: call.function.name, arguments: args), id: call.id)
                    }
                }
                messages.append(.assistant(content.map(messageText) ?? "", toolCalls: calls))
            case let .system(content, _), let .developer(content, _):
                messages.append(.system(messageText(content)))
            case let .tool(content, toolCallID):
                messages.append(.tool(messageText(content), id: toolCallID, name: toolNamesByCallID[toolCallID]))
            case let .user(.text(text), _):
                messages.append(.user(text))
            case let .user(.parts(parts), _):
                var texts: [String] = []
                var images: [UserInput.Image] = []
                for part in parts {
                    switch part {
                    case let .text(text): texts.append(text)
                    case let .imageURL(url, _) where preferredKind == .vlm:
                        if let image = decodeVisionImage(from: url) {
                            images.append(.ciImage(image))
                        } else {
                            assertionFailure()
                        }
                    case .imageURL, .audioBase64: break
                    }
                }
                if !texts.isEmpty || !images.isEmpty {
                    messages.append(.user(texts.joined(separator: "\n"), images: images))
                }
            }
        }

        let selectedTools = try body.selectedTools()
        if let directive = body.toolChoiceDirective {
            if let index = messages.firstIndex(where: { $0.role == .system }) {
                messages[index].content += "\n" + directive
            } else {
                messages.insert(.system(directive), at: 0)
            }
        }
        return .init(chat: messages, tools: convertToToolSpecs(selectedTools))
    }

    func generateParameters(body: ChatRequestBody) -> GenerateParameters {
        var parameters = GenerateParameters(maxTokens: max(body.maxCompletionTokens ?? 4096, 1))
        if let temperature = body.temperature, temperature.isFinite {
            parameters.temperature = Float(min(max(temperature, 0), 2))
        }
        return parameters
    }
}

@available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
public class MLXChatClientQueue: @unchecked Sendable {
    public nonisolated static let shared = MLXChatClientQueue()

    private let semaphore = DispatchSemaphore(value: 1)
    private let lock = NSLock()
    private var runningTokens: Set<UUID> = []

    init() {}

    @discardableResult
    public func acquire() -> UUID {
        let token = UUID()
        logger.debug("MLXChatClientQueue.acquire token: \(token.uuidString)")
        semaphore.wait()
        lock.withLock { _ = runningTokens.insert(token) }
        return token
    }

    public func release(token: UUID) {
        guard lock.withLock({ runningTokens.remove(token) != nil }) else { return }
        logger.debug("MLXChatClientQueue.release token: \(token.uuidString)")
        semaphore.signal()
    }
}

enum MLXToolCallFormatDetector {
    /// Priority matters: Qwen XML templates also wrap calls in `<tool_call>`,
    /// so `<function=` + `<parameter=` must match before the generic `.json` fallback.
    private static let patterns: [(markers: [String], format: ToolCallFormat)] = [
        (["<start_function_call>"], .gemma),
        (["[TOOL_CALLS]", "[ARGS]"], .mistral),
        (["<function=", "<parameter="], .xmlFunction),
        (["<|tool_call_start|>"], .lfm2),
        (["<tool_call>"], .json),
    ]

    static func detect(in modelDirectory: URL) -> ToolCallFormat? {
        let templateURL = modelDirectory.appendingPathComponent("chat_template.jinja")
        guard let template = try? String(contentsOf: templateURL, encoding: .utf8) else { return nil }
        return patterns.first { $0.markers.allSatisfy { template.contains($0) } }?.format
    }
}

private func messageText(_ content: ChatRequestBody.Message.MessageContent<String, [String]>) -> String {
    switch content {
    case let .text(text): text
    case let .parts(strings): strings.joined(separator: "\n")
    }
}

private func convertToToolSpecs(_ tools: [ChatRequestBody.Tool]) -> [[String: any Sendable]]? {
    guard !tools.isEmpty else { return nil }
    return tools.map { tool -> [String: any Sendable] in
        switch tool {
        case let .function(name, description, parameters, strict):
            let schema = sendableValue(.object(parameters ?? ["type": "object", "properties": [:]]))
            var fn: [String: any Sendable] = ["name": name, "description": description ?? "", "parameters": schema]
            if let strict {
                fn["strict"] = strict
            }
            return ["type": "function", "function": fn]
        }
    }
}

private func decodedToolArguments(_ arguments: String?) -> [String: any Sendable] {
    guard let data = arguments?.data(using: .utf8),
          let object = try? JSONDecoder().decode([String: AnyCodingValue].self, from: data)
    else { return [:] }
    return object.mapValues { sendableValue($0) }
}

private func sendableValue(_ value: AnyCodingValue) -> any Sendable {
    switch value {
    case .null: NSNull()
    case let .bool(value): value
    case let .int(value): value
    case let .double(value): value
    case let .string(value): value
    case let .array(array): array.map { sendableValue($0) }
    case let .object(dict): dict.mapValues { sendableValue($0) } as [String: any Sendable]
    }
}

private func decodeVisionImage(from url: URL) -> CIImage? {
    guard let payload = url.absoluteString.components(separatedBy: ";base64,").last,
          let data = Data(base64Encoded: payload),
          let raw = CIImage(data: data, options: [.applyOrientationProperty: true])
          ?? CGImageSourceCreateWithData(data as CFData, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }).map({ CIImage(cgImage: $0) })
    else { return nil }
    var image = normalizeOrigin(raw)
    if image.extent.width < 64 || image.extent.height < 64 {
        guard let fitted = aspectFit(image, edge: 64) else { return nil }
        image = fitted
    }
    return (image.extent.width > 512 || image.extent.height > 512) ? aspectFit(image, edge: 512) : image
}

private func aspectFit(_ image: CIImage, edge: CGFloat) -> CIImage? {
    let extent = image.extent.integral
    guard extent.width > 0, extent.height > 0 else { return nil }
    let scale = min(edge / extent.width, edge / extent.height)
    return normalizeOrigin(image.transformed(by: .init(scaleX: scale, y: scale)))
}

private func normalizeOrigin(_ image: CIImage) -> CIImage {
    let origin = image.extent.integral.origin
    guard origin != .zero else { return image }
    return image.transformed(by: .init(translationX: -origin.x, y: -origin.y))
}
