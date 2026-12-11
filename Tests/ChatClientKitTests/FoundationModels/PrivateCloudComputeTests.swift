@testable import ChatClientKit
import Foundation
import Testing

#if compiler(>=6.4)
    import FoundationModels

    struct PrivateCloudComputeMappingTests {
        @Test @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
        func `Availability maps every known reason`() {
            let cases: [(PrivateCloudComputeLanguageModel.Availability, PrivateCloudComputeAvailabilityState)] = [
                (.available, .available), (.unavailable(.deviceNotEligible), .unavailable(.deviceNotEligible)), (.unavailable(.systemNotReady), .unavailable(.systemNotReady)),
            ]
            for (input, expected) in cases {
                #expect(PrivateCloudComputeModel.availabilityState(from: input) == expected)
            }
        }

        @Test @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
        func `Errors map to app failures and unwrap tool call errors`() throws {
            let reset = Date(timeIntervalSince1970: 1_800_000_000)
            let tool = try AppleIntelligenceToolProxy(name: "noop", description: nil, parameters: nil)
            let offline = PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "offline"))
            let cases: [(any Error, PrivateCloudComputeFailure?)] = [
                (offline, .networkFailure),
                (PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(resetDate: reset, debugDescription: "limit")), .quotaLimitReached(resetDate: reset)),
                (PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(debugDescription: "limit")), .quotaLimitReached(resetDate: nil)),
                (PrivateCloudComputeLanguageModel.Error.serviceUnavailable(.init(debugDescription: "busy")), .serviceUnavailable),
                (PrivateCloudComputeUnavailableError(reason: .systemNotReady), .unavailable(.systemNotReady)),
                (LanguageModelSession.ToolCallError(tool: tool, underlyingError: offline), .networkFailure),
                (CancellationError(), nil),
                (URLError(.notConnectedToInternet), nil),
            ]
            for (error, expected) in cases {
                #expect(PrivateCloudComputeModel.failure(from: error) == expected)
            }
        }

        @Test @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
        func `Reasoning depth maps onto context reasoning levels`() {
            let cases: [(PrivateCloudComputeReasoningDepth?, ContextOptions.ReasoningLevel?)] = [(.light, .light), (.moderate, .moderate), (.deep, .deep), (nil, nil)]
            for (depth, level) in cases {
                #expect(PrivateCloudComputeChatClient.reasoningLevel(for: depth) == level)
            }
        }

        @Test @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
        func `Reasoning text joins text segments and skips signature-only entries`() {
            let entries: [Transcript.Entry] = [
                .reasoning(Transcript.Reasoning(segments: [], signature: Data([1, 2, 3]))),
                .reasoning(Transcript.Reasoning(segments: [.text(.init(content: "First, ")), .text(.init(content: "check the date."))])),
                .prompt(Transcript.Prompt(segments: [.text(.init(content: "ignored"))])),
            ]
            #expect(PrivateCloudComputeChatClient.reasoningText(in: entries) == "First, check the date.")
            #expect(PrivateCloudComputeChatClient.reasoningText(in: [Transcript.Entry]()) == "")
        }

        @Test @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
        func `Session context sends history as transcript and applies reasoning depth`() throws {
            let body = ChatRequestBody(messages: [
                .system(content: .text("Be brief.")), .user(content: .text("First question")),
                .assistant(content: .text("First answer")), .user(content: .text("Second question")),
            ])
            let context = try PrivateCloudComputeChatClient(configuration: .init(reasoningDepth: .deep)).makeSessionContext(body: body)
            #expect(context.prompt == "Second question" && Array(context.session.transcript).count == 3)
            #expect(context.contextOptions.reasoningLevel == .deep && context.options.temperature == nil)
            #expect(context.historyEntries == 2 && context.tools == 0 && context.instructionsLength == "Be brief.".count)
        }

        @Test @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
        func `A snapshot that rewrites earlier text is reported, growth is not`() {
            var state = AppleIntelligenceStreamState(), events: [PrivateCloudComputeStreamEvent] = []
            _ = state.delta(for: "Hello")
            PrivateCloudComputeChatClient.reportRewrite(of: .content, from: state, to: "Hello there") { events.append($0) }
            #expect(events.isEmpty)
            PrivateCloudComputeChatClient.reportRewrite(of: .content, from: state, to: "Hi") { events.append($0) }
            if case let .snapshotRewritten(field, previousLength, newLength) = events.first, events.count == 1 {
                #expect(field == .content && previousLength == 5 && newLength == 2)
            } else {
                Issue.record("expected a rewrite event")
            }
        }
    }

    struct PrivateCloudComputeToolSkippingTests {
        @Test @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
        func `Cloud session counts passed and skipped tools`() throws {
            let body = ChatRequestBody(messages: [.user(content: .text("Search the web"))], tools: [appleIntelligenceWebSearchTool, appleIntelligenceBrokenTool])
            let context = try PrivateCloudComputeChatClient().makeSessionContext(body: body)
            #expect(context.tools == 1 && context.skippedTools == ["broken"])
        }
    }
#endif

struct PrivateCloudComputeIdentityTests {
    @Test func `Model identifier is distinct from the on-device model`() {
        #expect(PrivateCloudComputeIdentity.modelIdentifier == "apple.intelligence.cloud" && PrivateCloudComputeIdentity.modelIdentifier != "apple.intelligence.ondevice")
    }

    @Test func `Supported OS needs the SDK and iOS or macOS 27`() {
        if PrivateCloudComputeIdentity.isSupportedOperatingSystem {
            #expect(PrivateCloudComputeIdentity.isCompiledIn)
        }
        #if compiler(>=6.4)
            if #available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *) {
                #expect(PrivateCloudComputeIdentity.isSupportedOperatingSystem)
            }
        #endif
    }

    @Test func `Availability state reports available only for available`() {
        #expect(PrivateCloudComputeAvailabilityState.available.isAvailable)
        #expect(![PrivateCloudComputeUnavailableReason.deviceNotEligible, .operatingSystemTooOld].contains { PrivateCloudComputeAvailabilityState.unavailable($0).isAvailable })
    }
}
