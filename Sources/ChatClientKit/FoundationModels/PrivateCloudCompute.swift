import Foundation

/// App-facing Private Cloud Compute identity and state, free of FoundationModels
/// so it compiles and tests on every OS and SDK.
public enum PrivateCloudComputeIdentity {
    public static let modelIdentifier = "apple.intelligence.cloud", canonicalName = "Apple Intelligence Cloud"
    /// Safe budget for request building; Apple documents the real window as 32K.
    public static let contextLength = 32000
    #if compiler(>=6.4)
        public static var isCompiledIn: Bool {
            true
        }

        public static var isSupportedOperatingSystem: Bool {
            if #available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *) {
                true
            } else {
                false
            }
        }
    #else
        public static var isCompiledIn: Bool {
            false
        }

        public static var isSupportedOperatingSystem: Bool {
            false
        }
    #endif
}

public enum PrivateCloudComputeUnavailableReason: Sendable, Equatable { case operatingSystemTooOld, deviceNotEligible, systemNotReady, other(String) }

public enum PrivateCloudComputeAvailabilityState: Sendable, Equatable {
    case available, unavailable(PrivateCloudComputeUnavailableReason)
    public var isAvailable: Bool {
        self == .available
    }
}

public enum PrivateCloudComputeFailure: Sendable, Equatable { case networkFailure, quotaLimitReached(resetDate: Date?), serviceUnavailable, unavailable(PrivateCloudComputeUnavailableReason) }
public enum PrivateCloudComputeReasoningDepth: String, CaseIterable, Sendable { case light, moderate, deep }

public struct PrivateCloudComputeUnavailableError: LocalizedError, Sendable, Equatable {
    public let reason: PrivateCloudComputeUnavailableReason
    public init(reason: PrivateCloudComputeUnavailableReason) {
        self.reason = reason
    }

    public var errorDescription: String? {
        "Apple Intelligence Cloud is unavailable: \(reason)"
    }
}

/// Request lifecycle events for app logging; lengths count cumulative characters and snapshot `index` is 1-based.
public enum PrivateCloudComputeStreamEvent: Sendable {
    case sessionCreated(historyEntries: Int, tools: Int, instructionsLength: Int, promptLength: Int, reasoningDepth: PrivateCloudComputeReasoningDepth?)
    case requestSent
    case snapshot(index: Int, contentLength: Int, reasoningLength: Int, transcriptEntries: Int)
    case snapshotRewritten(field: Field, previousLength: Int, newLength: Int)
    case toolCallCaptured(name: String)
    case finished(snapshots: Int, contentLength: Int, reasoningLength: Int)
    case cancelled(snapshots: Int)
    case failed(snapshots: Int, error: any Error)
    public enum Field: String, Sendable { case content, reasoning }
}

#if compiler(>=6.4)
    public import FoundationModels

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    public final class PrivateCloudComputeModel: Sendable {
        public static let shared = PrivateCloudComputeModel()
        public let languageModel: PrivateCloudComputeLanguageModel
        public var availabilityState: PrivateCloudComputeAvailabilityState {
            Self.availabilityState(from: languageModel.availability)
        }

        public var modelIdentifier: String {
            PrivateCloudComputeIdentity.modelIdentifier
        }

        public var canonicalName: String {
            PrivateCloudComputeIdentity.canonicalName
        }

        init(languageModel: PrivateCloudComputeLanguageModel = .init()) {
            self.languageModel = languageModel
        }

        public static func availabilityState(from availability: PrivateCloudComputeLanguageModel.Availability) -> PrivateCloudComputeAvailabilityState {
            switch availability {
            case .available: .available
            case .unavailable(.deviceNotEligible): .unavailable(.deviceNotEligible)
            case .unavailable(.systemNotReady): .unavailable(.systemNotReady)
            case let .unavailable(reason): .unavailable(.other(String(describing: reason)))
            }
        }

        public static func failure(from error: any Error) -> PrivateCloudComputeFailure? {
            switch error {
            case let error as PrivateCloudComputeUnavailableError: .unavailable(error.reason)
            case PrivateCloudComputeLanguageModel.Error.networkFailure: .networkFailure
            case let PrivateCloudComputeLanguageModel.Error.quotaLimitReached(info): .quotaLimitReached(resetDate: info.resetDate)
            case PrivateCloudComputeLanguageModel.Error.serviceUnavailable: .serviceUnavailable
            case let error as LanguageModelSession.ToolCallError: failure(from: error.underlyingError)
            default: nil
            }
        }
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    public final class PrivateCloudComputeChatClient: ChatService, @unchecked Sendable {
        public struct Configuration: Sendable {
            public var persona: String
            public var reasoningDepth: PrivateCloudComputeReasoningDepth?
            public var eventHandler: (@Sendable (PrivateCloudComputeStreamEvent) -> Void)?
            public init(persona: String = "", reasoningDepth: PrivateCloudComputeReasoningDepth? = nil, eventHandler: (@Sendable (PrivateCloudComputeStreamEvent) -> Void)? = nil) {
                (self.persona, self.reasoningDepth, self.eventHandler) = (persona, reasoningDepth, eventHandler)
            }
        }

        @dynamicMemberLookup struct SessionContext {
            let base: FoundationModelsSessionContext
            let contextOptions: ContextOptions
            subscript<T>(dynamicMember keyPath: KeyPath<FoundationModelsSessionContext, T>) -> T {
                base[keyPath: keyPath]
            }
        }

        public let errorCollector = ErrorCollector.new()
        let configuration: Configuration
        public init(configuration: Configuration = .init()) {
            self.configuration = configuration
        }

        static func reasoningLevel(for depth: PrivateCloudComputeReasoningDepth?) -> ContextOptions.ReasoningLevel? {
            switch depth {
            case .light: .light
            case .moderate: .moderate
            case .deep: .deep
            case nil: nil
            }
        }

        func makeSessionContext(body: ChatRequestBody) throws -> SessionContext {
            let model = PrivateCloudComputeModel.shared.languageModel
            let base = try FoundationModelsSessionContext.make(body: body, persona: configuration.persona, defaultTemperature: nil) { tools, instructions, transcript in
                transcript.map { LanguageModelSession(model: model, tools: tools, transcript: $0) } ?? LanguageModelSession(model: model, tools: tools, instructions: instructions)
            }
            return SessionContext(base: base, contextOptions: ContextOptions(reasoningLevel: Self.reasoningLevel(for: configuration.reasoningDepth)))
        }

        /// Extracts text segments from reasoning entries, ignoring signature-only entries.
        static func reasoningText(in entries: some Collection<Transcript.Entry>) -> String {
            var text = ""
            for case let .reasoning(reasoning) in entries {
                for case let .text(segment) in reasoning.segments {
                    text += segment.content
                }
            }
            return text
        }

        public func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
            // Availability says nothing about network reachability; that arrives as `.networkFailure`.
            if case let .unavailable(reason) = PrivateCloudComputeModel.shared.availabilityState {
                throw PrivateCloudComputeUnavailableError(reason: reason)
            }
            let context = try makeSessionContext(body: body)
            configuration.eventHandler?(.sessionCreated(historyEntries: context.historyEntries, tools: context.tools, instructionsLength: context.instructionsLength, promptLength: context.prompt.count, reasoningDepth: configuration.reasoningDepth))
            return makeFoundationModelsStream(eventHandler: configuration.eventHandler, inspectSnapshot: { (Self.reasoningText(in: $0.transcriptEntries), $0.transcriptEntries.count) }) {
                context.session.streamResponse(to: context.prompt, options: context.options, contextOptions: context.contextOptions)
            }
        }

        static func reportRewrite(of field: PrivateCloudComputeStreamEvent.Field, from state: AppleIntelligenceStreamState, to fullText: String, _ report: (PrivateCloudComputeStreamEvent) -> Void) {
            guard !fullText.hasPrefix(state.accumulatedText) else { return }
            report(.snapshotRewritten(field: field, previousLength: state.accumulatedText.count, newLength: fullText.count))
        }
    }
#endif
