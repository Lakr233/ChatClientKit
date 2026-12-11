internal import FoundationModels
import Foundation

public enum AppleIntelligenceAvailabilityState: Sendable, Equatable { case available, unavailable(String) }

@available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
public final class AppleIntelligenceModel: Sendable {
    public static let shared = AppleIntelligenceModel()
    public static let frameworkUnavailableReason = "frameworkUnavailable"
    public var isAvailable: Bool {
        availabilityState == .available
    }

    public var modelIdentifier: String {
        "apple.intelligence.ondevice"
    }

    public var canonicalName: String {
        "Apple Intelligence"
    }

    init() {}

    public var availabilityState: AppleIntelligenceAvailabilityState {
        let availability = SystemLanguageModel.default.availability
        return switch availability {
        case .available: .available
        case let .unavailable(reason): .unavailable(String(describing: reason))
        @unknown default: .unavailable(String(describing: availability))
        }
    }
}

@available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
public class AppleIntelligenceChatClient: ChatService, @unchecked Sendable {
    public struct Configuration: Sendable {
        public var persona, streamingPersona: String
        public var defaultTemperature: Double
        public init(persona: String = "", streamingPersona: String = "", defaultTemperature: Double = 0.75) {
            (self.persona, self.streamingPersona, self.defaultTemperature) = (persona, streamingPersona, defaultTemperature)
        }
    }

    public let errorCollector = ErrorCollector.new()
    let configuration: Configuration
    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    public func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        guard AppleIntelligenceModel.shared.isAvailable else {
            throw NSError(domain: "AppleIntelligence", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Apple Intelligence is not available.")])
        }
        let context = try makeSessionContext(body: body, persona: configuration.streamingPersona)
        return makeFoundationModelsStream { context.session.streamResponse(to: context.prompt, options: context.options) }
    }

    func makeSessionContext(body: ChatRequestBody, persona: String) throws -> FoundationModelsSessionContext {
        try .make(body: body, persona: persona, defaultTemperature: configuration.defaultTemperature) { tools, instructions, transcript in
            transcript.map { LanguageModelSession(tools: tools, transcript: $0) } ?? LanguageModelSession(tools: tools, instructions: instructions)
        }
    }
}

@available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
struct FoundationModelsSessionContext {
    let session: LanguageModelSession
    let prompt: String
    let options: GenerationOptions
    let historyEntries, tools, instructionsLength: Int
    let skippedTools: [String]

    static func make(body: ChatRequestBody, persona: String, defaultTemperature: Double?, makeSession: ([any Tool], String, Transcript?) -> LanguageModelSession) throws -> Self {
        let conversion = try AppleIntelligenceToolProxy.makeProxies(from: body.selectedTools(), toolChoice: body.toolChoice)
        let instructions = AppleIntelligencePromptBuilder.makeInstructions(persona: persona, messages: body.messages, additionalDirectives: body.toolChoiceDirective.map { [$0] } ?? [])
        let history = AppleIntelligencePromptBuilder.makeHistory(from: body.messages)
        let transcript = history.isEmpty ? nil : AppleIntelligencePromptBuilder.makeTranscript(instructions: instructions, tools: conversion.tools, history: history)
        let temp = body.temperature.flatMap { $0.isFinite ? $0 : nil } ?? defaultTemperature.map { $0.isFinite ? $0 : 0.75 }
        let options = GenerationOptions(temperature: temp.map { min(max($0, 0), 2) }, maximumResponseTokens: body.maxCompletionTokens.flatMap { $0 > 0 ? $0 : nil })
        return Self(session: makeSession(conversion.tools, instructions, transcript), prompt: AppleIntelligencePromptBuilder.makePrompt(from: body.messages),
                    options: options, historyEntries: history.count, tools: conversion.tools.count, instructionsLength: instructions.count, skippedTools: conversion.skipped.map(\.name))
    }
}

@available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
func makeFoundationModelsStream(
    eventHandler: (@Sendable (PrivateCloudComputeStreamEvent) -> Void)? = nil,
    inspectSnapshot: (@Sendable (LanguageModelSession.ResponseStream<String>.Snapshot) -> (reasoning: String, transcriptEntries: Int))? = nil,
    makeResponseStream: sending @escaping () -> LanguageModelSession.ResponseStream<String>
) -> AnyAsyncSequence<ChatResponseChunk> {
    let (stream, continuation) = AsyncThrowingStream.makeStream(of: ChatResponseChunk.self)
    let task = Task {
        var textState = AppleIntelligenceStreamState(), reasoningState = AppleIntelligenceStreamState(), snapshots = 0
        do {
            eventHandler?(.requestSent)
            // Each snapshot holds everything generated so far, so only forward growth.
            for try await snapshot in makeResponseStream() {
                snapshots += 1
                if let (reasoning, entries) = inspectSnapshot?(snapshot) {
                    eventHandler?(.snapshot(index: snapshots, contentLength: snapshot.content.count, reasoningLength: reasoning.count, transcriptEntries: entries))
                    if let delta = reasoningState.delta(for: reasoning, onRewrite: { eventHandler?(.snapshotRewritten(field: .reasoning, previousLength: $0, newLength: $1)) }) {
                        continuation.yield(.reasoning(delta))
                    }
                }
                if let delta = textState.delta(for: snapshot.content, onRewrite: { eventHandler?(.snapshotRewritten(field: .content, previousLength: $0, newLength: $1)) }) {
                    continuation.yield(.text(delta))
                }
            }
            eventHandler?(.finished(snapshots: snapshots, contentLength: textState.accumulatedText.count, reasoningLength: reasoningState.accumulatedText.count))
            continuation.finish()
        } catch is CancellationError {
            eventHandler?(.cancelled(snapshots: snapshots))
            continuation.finish()
        } catch let error as LanguageModelSession.ToolCallError where error.underlyingError is AppleIntelligenceToolError {
            if case let .invocationCaptured(request) = error.underlyingError as? AppleIntelligenceToolError {
                eventHandler?(.toolCallCaptured(name: request.name))
                continuation.yield(textState.toolChunk(for: request))
            }
            continuation.finish()
        } catch {
            eventHandler?(.failed(snapshots: snapshots, error: error))
            continuation.finish(throwing: error)
        }
    }
    continuation.onTermination = { _ in task.cancel() }
    return AnyAsyncSequence(stream)
}

struct AppleIntelligenceStreamState {
    private(set) var accumulatedText = ""
    mutating func textChunk(for fullText: String) -> ChatResponseChunk? {
        delta(for: fullText).map { .text($0) }
    }

    func toolChunk(for request: ToolRequest) -> ChatResponseChunk {
        .tool(request)
    }

    /// Returns text added since the previous snapshot, or nil when unchanged or rewritten.
    mutating func delta(for fullText: String, onRewrite: ((Int, Int) -> Void)? = nil) -> String? {
        let previous = accumulatedText
        accumulatedText = fullText
        guard fullText.hasPrefix(previous) else { onRewrite?(previous.count, fullText.count); return nil }
        let delta = String(fullText.dropFirst(previous.count))
        return delta.isEmpty ? nil : delta
    }
}
