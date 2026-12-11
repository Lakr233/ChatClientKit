@testable import ChatClientKit
import Foundation
import os
import Testing

struct ToolDeltaStreamingTests {
    @Test
    func `RemoteCompletionsChatClient streams incremental tool deltas with stable IDs`() async throws {
        let recorded = OSAllocatedUnfairLock<[ToolRequest]>(initialState: [])
        let chunks = try await TestHelpers.streamCompletionsChunks(
            payloads: [
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"get_weather","arguments":"{\"city\":"}}]}}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Tokyo\"}"}}]}}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":""}}]}}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":1,"type":"function","function":{"name":"lookup","arguments":"{\"q\":"}}]}}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"\"swift\"}"}}]}}]}"#,
            ],
            onToolDelta: { snapshot in recorded.withLock { $0.append(snapshot) } }
        )

        let deltas = recorded.withLock { $0 }
        #expect(deltas.count == 4)
        #expect(deltas[0] == ToolRequest(id: "call_1", name: "get_weather", args: #"{"city":"#))
        #expect(deltas[1] == ToolRequest(id: "call_1", name: "get_weather", args: #"{"city":"Tokyo"}"#))
        let fallbackID = deltas[2].id
        #expect(!fallbackID.isEmpty)
        #expect(deltas[2] == ToolRequest(id: fallbackID, name: "lookup", args: #"{"q":"#))
        #expect(deltas[3] == ToolRequest(id: fallbackID, name: "lookup", args: #"{"q":"swift"}"#))
        #expect(chunks.compactMap(\.toolValue) == [deltas[1], deltas[3]])
    }

    @Test
    func `RemoteResponsesChatClient streams incremental tool deltas with stable aliased call ID`() async throws {
        let recorded = OSAllocatedUnfairLock<[ToolRequest]>(initialState: [])
        let chunks = try await TestHelpers.streamResponsesChunks(
            payloads: [
                #"{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_resp_1","name":"search","arguments":""}}"#,
                #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"{\"q\":"}"#,
                #"{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"\"swift\"}"}"#,
                #"{"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":0,"arguments":"{\"q\":\"swift\"}"}"#,
                #"{"type":"response.completed"}"#,
            ],
            onToolDelta: { snapshot in recorded.withLock { $0.append(snapshot) } }
        )

        let expectedFinal = ToolRequest(id: "call_resp_1", name: "search", args: #"{"q":"swift"}"#)
        #expect(recorded.withLock { $0 } == [
            ToolRequest(id: "call_resp_1", name: "search", args: ""),
            ToolRequest(id: "call_resp_1", name: "search", args: #"{"q":"#),
            expectedFinal,
        ])
        #expect(chunks.compactMap(\.toolValue) == [expectedFinal])
    }

    @Test
    func `Default ChatService streamingChat(body:onToolDelta:) forwards directly to streamingChat(body:)`() async throws {
        let expected: [ChatResponseChunk] = [.text("hello"), .tool(ToolRequest(id: "call_plain", name: "ping", args: "{}"))]
        let service = PlainChatService(chunks: expected)
        let deltaCount = OSAllocatedUnfairLock(initialState: 0)

        let stream = try await service.streamingChat(body: ChatRequestBody(model: "plain", messages: [.user(content: .text("hi"))])) { _ in deltaCount.withLock { $0 += 1 } }
        let received = try await TestHelpers.collectChunks(from: stream)
        #expect(received == expected)
        #expect(service.capturedModel == "plain")
        #expect(deltaCount.withLock { $0 } == 0)
    }
}

private final class PlainChatService: ChatService, Sendable {
    let errorCollector = ErrorCollector.new()
    private let chunks: [ChatResponseChunk]
    private let lastModel = OSAllocatedUnfairLock<String?>(initialState: nil)
    var capturedModel: String? {
        lastModel.withLock { $0 }
    }

    init(chunks: [ChatResponseChunk]) {
        self.chunks = chunks
    }

    func streamingChat(body: ChatRequestBody) async throws -> AnyAsyncSequence<ChatResponseChunk> {
        lastModel.withLock { $0 = body.model }
        let snapshot = chunks
        return AsyncStream { continuation in
            for chunk in snapshot {
                continuation.yield(chunk)
            }
            continuation.finish()
        }.eraseToAnyAsyncSequence()
    }
}
