@testable import ChatClientKit
import Foundation
import Testing

struct RemoteCompletionsChatClientUnitTests {
    @Test
    func `URL request omits Authorization header when API key is empty`() throws {
        let client = TestHelpers.makeMockCompletionsClient(apiKey: "", additionalHeaders: ["cf-aig-authorization": "Bearer gateway-token"])
        let request = try client.makeURLRequest(body: ChatRequestBody(messages: [.user(content: .text("Hello"))]))
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "cf-aig-authorization") == "Bearer gateway-token")
    }

    @Test
    func `Chat completion request when server returns error throws decoded error`() async throws {
        let errorData = Data(#"{"status":401,"error":"unauthorized","message":"Invalid API key"}"#.utf8)
        let client = TestHelpers.makeMockCompletionsClient(events: [.error(EventSourceError.connectionError(statusCode: 401, response: errorData)), .closed])
        _ = try await client.chat(body: ChatRequestBody(messages: [.user(content: .text("Hello"))]))
        #expect(client.collectedErrors == "Invalid API key")
    }

    @Test
    func `Streaming chat completion request emits reasoning and tool calls`() async throws {
        let client = TestHelpers.makeMockCompletionsClient(events: TestHelpers.sseEvents(from: [
            #"{"choices":[{"delta":{"content":"<think>internal</think>Visible"}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"foo","arguments":"{\"value\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"42}"}}]}}]}"#,
        ]))

        let received = try await TestHelpers.collectChunks(from: client.streamingChat(body: ChatRequestBody(messages: [.user(content: .text("Hello"))])))
        #expect(received.compactMap(\.reasoningValue).first == "internal")
        #expect(received.compactMap(\.textValue).last == "Visible")
        let toolCall = try #require(received.compactMap(\.toolValue).first)
        #expect(toolCall.name == "foo" && toolCall.args == #"{"value":42}"#)

        let bodyJSON = try TestHelpers.jsonObject(from: #require(client.mockEventFactory?.lastRequest))
        #expect(bodyJSON["stream"] as? Bool == true)
    }

    @Test
    func `Streaming chat completion forwards explicit reasoning field`() async throws {
        let received = try await TestHelpers.streamCompletionsChunks(
            payloads: [#"{"choices":[{"delta":{"reasoning":"plan","content":"Visible answer"}}]}"#],
            body: ChatRequestBody(messages: [.user(content: .text("Hello"))]), includeDone: false
        )
        #expect(received.compactMap(\.reasoningValue).first == "plan")
        #expect(received.compactMap(\.textValue).first == "Visible answer")
    }
}

/// Provider-specific tool-call fields, such as Gemini's `extra_content.google.thought_signature`,
/// must survive parsing and be echoed back unchanged on the follow-up request.
struct ToolCallExtraFieldsTests {
    static let signature = "CsQBAXLI2nw+test/signature=="
    static let extraContent: [String: AnyCodingValue] = ["extra_content": ["google": ["thought_signature": .string(signature)]]]

    @Test
    func `Streamed tool call keeps provider extra fields`() async throws {
        let chunks = try await TestHelpers.streamCompletionsChunks(payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"foo","arguments":"{\"value\":"},"extra_content":{"google":{"thought_signature":"\#(Self.signature)"}}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"42}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_2","type":"function","function":{"name":"bar","arguments":"{}"}}]}}]}"#,
        ], model: "gemini-test", includeDone: false)

        let calls = chunks.compactMap(\.toolValue)
        #expect(calls.count == 2)
        let first = try #require(calls.first)
        #expect(first.id == "call_1" && first.args == #"{"value":42}"#)
        #expect(first.extraFields == Self.extraContent)
        // Gemini signs only the first call of a step; the next one stays clean.
        #expect(calls.last?.extraFields == nil)
    }

    @Test
    func `Non-streamed tool call keeps provider extra fields`() throws {
        let json = #"{"choices":[{"message":{"tool_calls":[{"id":"call_1","type":"function","function":{"name":"foo","arguments":"{}"},"extra_content":{"google":{"thought_signature":"\#(Self.signature)"}}}]}}]}"#
        let chunks = try RemoteCompletionsChatResponseDecoder().decodeResponse(from: Data(json.utf8))
        let call = try #require(chunks.compactMap(\.toolValue).first)
        #expect(call.extraFields == Self.extraContent)
    }

    @Test
    func `Follow-up request echoes provider extra fields unchanged`() throws {
        let request = ToolRequest(id: "call_1", name: "foo", args: "{}", extraFields: Self.extraContent)
        let body = ChatRequestBody(messages: [
            .user(content: .text("Hi")),
            .assistant(toolCalls: [.init(id: request.id, function: .init(name: request.name, arguments: request.args), extraFields: request.extraFields)]),
            .tool(content: .text("ok"), toolCallID: request.id),
        ])

        let urlRequest = try TestHelpers.makeMockCompletionsClient(model: "gemini-test", apiKey: "").makeURLRequest(body: body)
        let json = try TestHelpers.jsonObject(from: urlRequest)
        let messages = try #require(json["messages"] as? [[String: Any]])
        let assistant = try #require(messages.first { $0["role"] as? String == "assistant" })
        let toolCall = try #require((assistant["tool_calls"] as? [[String: Any]])?.first)
        let google = try #require((toolCall["extra_content"] as? [String: Any])?["google"] as? [String: Any])
        #expect(google["thought_signature"] as? String == Self.signature)
        #expect(toolCall["id"] as? String == "call_1" && toolCall["type"] as? String == "function")
    }

    @Test
    func `Tool call without extra fields encodes exactly as before`() throws {
        // Compare in the form requests are sent: key order is unspecified without sortedKeys.
        let encoder = JSONEncoder.stableRequestEncoder
        let callData = try encoder.encode(ChatRequestBody.Message.ToolCall(id: "call_1", function: .init(name: "foo", arguments: #"{"value":42}"#)))
        let legacyData = try encoder.encode(LegacyToolCall(id: "call_1", function: .init(name: "foo", arguments: #"{"value":42}"#)))
        #expect(callData == legacyData)
        let noArgsData = try encoder.encode(ChatRequestBody.Message.ToolCall(id: "call_2", function: .init(name: "bar")))
        let legacyNoArgsData = try encoder.encode(LegacyToolCall(id: "call_2", function: .init(name: "bar", arguments: nil)))
        #expect(noArgsData == legacyNoArgsData)
        #expect(ChatRequestBody.Message.ToolCall(id: "call_1", function: .init(name: "foo"), extraFields: [:]).extraFields == nil)
    }

    @Test
    func `Stored ToolRequest JSON omits extra fields`() throws {
        let plain = ToolRequest(id: "call_1", name: "foo", args: "{}")
        let signed = ToolRequest(id: "call_1", name: "foo", args: "{}", extraFields: Self.extraContent)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let signedData = try encoder.encode(signed), plainData = try encoder.encode(plain)
        #expect(signedData == plainData)
        let object = try TestHelpers.jsonObject(from: signedData)
        #expect(Set(object.keys) == ["id", "name", "args"])

        let decoded = try JSONDecoder().decode(ToolRequest.self, from: signedData)
        #expect(decoded == plain && decoded.extraFields == nil)
    }

    @Test
    func `Argument repair and request normalization keep extra fields`() {
        let repaired = ToolCallArgumentRepair.normalize(request: ToolRequest(id: "call_1", name: "foo", args: "", extraFields: Self.extraContent), using: nil)
        #expect(repaired.args == "{}" && repaired.extraFields == Self.extraContent)

        let calls = ToolCallArgumentRepair.normalize(toolCalls: [.init(id: "call_1", function: .init(name: "foo", arguments: ""), extraFields: Self.extraContent)], using: nil)
        #expect(calls?.first?.extraFields == Self.extraContent)

        let normalized = ChatRequest.normalizeToolCalls([.init(id: " call_1 ", function: .init(name: "foo", arguments: "{}"), extraFields: Self.extraContent)])
        #expect(normalized?.first?.extraFields == Self.extraContent)
    }
}

/// Mirror of the tool-call payload before extra fields existed; its synthesized encoding is the wire format other providers already accept.
private struct LegacyToolCall: Encodable {
    struct Function: Encodable { let name: String; let arguments: String? }
    let id: String; let type = "function"; let function: Function
}
