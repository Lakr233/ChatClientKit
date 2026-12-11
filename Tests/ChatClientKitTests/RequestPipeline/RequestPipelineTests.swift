@testable import ChatClientKit
import Foundation
import Testing

struct ChatRequestBuilderTests {
    @Test
    func `Builder normalizes whitespace and produces canonical body`() throws {
        let request = ChatRequest {
            ChatRequest.model(" gpt-test ")
            ChatRequest.temperature(0.4)
            ChatRequest.messages {
                ChatRequest.Message.system(content: .text("  system prompt  "))
                ChatRequest.Message.user(content: .text(" hello  "))
                ChatRequest.Message.assistant(content: .text(" ok "))
            }
        }
        let body = try request.asChatRequestBody()
        #expect(body.model == "gpt-test")
        #expect(body.temperature == 0.4)
        let normalized = body.messages.map(textMessageParts)
        #expect(normalized.map(\.role) == ["system", "user", "assistant"])
        #expect(normalized.map(\.text) == ["system prompt", "hello", "ok"])
        #expect(normalized.allSatisfy { $0.name == nil })
    }

    @Test
    func `Request builder allows composition via appendMessages`() throws {
        let request = ChatRequest {
            ChatRequest.model("demo")
            ChatRequest.messages { .system(content: .text("You are helpful")) }
            ChatRequest.appendMessages {
                ChatRequest.Message.user(content: .text("First"))
                ChatRequest.Message.user(content: .text("Second"))
            }
        }
        let body = try request.asChatRequestBody()
        #expect(body.messages.count == 3)
        let last = try textMessageParts(#require(body.messages.last))
        #expect(last.role == "user")
        #expect(last.text == "Second")
    }

    private func textMessageParts(_ message: ChatRequestBody.Message) -> (role: String, text: String?, name: String?) {
        switch message {
        case let .system(.text(text), name): ("system", text, name)
        case let .user(.text(text), name): ("user", text, name)
        case let .assistant(.some(.text(text)), _, _): ("assistant", text, nil)
        default: (message.role, nil, nil)
        }
    }
}

struct RequestSanitizerTests {
    @Test
    func `Sanitizer preserves tool call structure, toolChoice, and preservesReasoningContent`() {
        let toolCall = ChatRequestBody.Message.ToolCall(id: "tool-1", function: .init(name: "search_web", arguments: #"{"q":"hello"}"#))
        var body = ChatRequestBody(
            model: "moonshotai/kimi-k2.5",
            messages: [.user(content: .text("please search")), .assistant(content: nil, toolCalls: [toolCall])],
            toolChoice: .function(name: "search_web")
        )
        body.preservesReasoningContent = true

        let sanitized = RequestSanitizer().sanitize(body)
        #expect(sanitized.messages.count >= 2)
        #expect(sanitized.messages[0].role == "user")
        #expect(sanitized.messages[1].role == "assistant")
        #expect(sanitized.toolChoice == .function(name: "search_web"))
        #expect(sanitized.preservesReasoningContent)
    }

    @Test
    func `Sanitizer repairs empty tool arguments using required schema fields`() throws {
        let body = ChatRequestBody(
            model: "fireworks-ai",
            messages: [.assistant(content: nil, toolCalls: [.init(id: "tool-1", function: .init(name: "scrape_web_page", arguments: ""))])],
            tools: [.function(
                name: "scrape_web_page", description: "Scrape a page.",
                parameters: ["type": "object", "properties": ["url": ["type": "string"]], "required": ["url"], "additionalProperties": false],
                strict: true
            )]
        )

        let encoded = try JSONEncoder().encode(RequestSanitizer().sanitize(body))
        let json = try TestHelpers.jsonObject(from: encoded)
        let messages = try #require(json["messages"] as? [[String: Any]])
        let toolCalls = try #require(messages.first?["tool_calls"] as? [[String: Any]])
        let function = try #require(toolCalls.first?["function"] as? [String: Any])
        #expect(function["arguments"] as? String == #"{"url":""}"#)
    }

    @Test
    func `Tool argument repair falls back to empty object without schema`() {
        #expect(ToolCallArgumentRepair.normalize(arguments: "", forToolNamed: "unknown_tool", using: nil) == "{}")
    }
}

/// Regression coverage: assistant reasoning must stay omitted from default chat-completions requests.
struct AssistantReasoningStrippingTests {
    struct Case: Sendable { let messages: [ChatRequestBody.Message]; let forbidden, expected: [String] }

    static let cases: [Case] = [
        .init(
            messages: [.user(content: .text("hi")), .assistant(content: .text("answer"), toolCalls: nil, reasoning: "step 1\nstep 2"), .user(content: .text("follow up"))],
            forbidden: ["\"reasoning\"", "step 1", "step 2"], expected: ["\"answer\""]
        ),
        .init(
            messages: [.assistant(content: nil, toolCalls: [.init(id: "call_1", function: .init(name: "lookup", arguments: "{}"))], reasoning: "I should call lookup.")],
            forbidden: ["\"reasoning\"", "I should call lookup."], expected: ["\"tool_calls\"", "\"call_1\""]
        ),
    ]

    @Test(arguments: cases)
    func `Assistant message omits reasoning from encoded body`(_ testCase: Case) throws {
        let data = try JSONEncoder.stableRequestEncoder.encode(ChatRequestBody(model: "test-model", messages: testCase.messages))
        let json = try #require(String(data: data, encoding: .utf8))
        for token in testCase.forbidden {
            #expect(!json.contains(token))
        }
        for token in testCase.expected {
            #expect(json.contains(token))
        }
    }
}

/// Regression coverage for FlowDown#273: deterministic key ordering preserves prefix caching.
struct ToolSchemaStableEncodingTests {
    @Test
    func `AnyCodingValue object encodes keys in lexicographic order`() throws {
        let value: AnyCodingValue = .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object(["start_date": .object(["type": .string("string")]), "end_date": .object(["type": .string("string")]), "include_all_day_events": .object(["type": .string("boolean")])]),
        ])
        let data = try JSONEncoder.stableRequestEncoder.encode(value)
        let json = try #require(String(data: data, encoding: .utf8))
        try assertKeyOrder(json, ["\"additionalProperties\"", "\"properties\"", "\"type\""])
        try assertKeyOrder(json, ["\"end_date\"", "\"include_all_day_events\"", "\"start_date\""])
    }

    @Test
    func `AnyCodingValue produces identical bytes across repeated encodings`() throws {
        let schemaA: AnyCodingValue = .object([
            "type": "object", "additionalProperties": false,
            "properties": .object(["alpha": .object(["type": "string"]), "beta": .object(["type": "string"]), "gamma": .object(["type": "boolean"]), "delta": .object(["type": "integer"])]),
        ])
        let schemaB: AnyCodingValue = .object([
            "additionalProperties": false,
            "properties": .object(["delta": .object(["type": "integer"]), "gamma": .object(["type": "boolean"]), "beta": .object(["type": "string"]), "alpha": .object(["type": "string"])]),
            "type": "object",
        ])
        let encoder = JSONEncoder.stableRequestEncoder
        let dataA = try encoder.encode(schemaA)
        let dataB = try encoder.encode(schemaB)
        #expect(dataA == dataB)
    }

    @Test
    func `Chat request body emits stable tool schema across encodes`() throws {
        let body = makeBody(includeRequired: true)
        let encoder = JSONEncoder.stableRequestEncoder
        let first = try encoder.encode(body)
        let second = try encoder.encode(body)
        #expect(first == second)
        let json = try #require(String(data: first, encoding: .utf8))
        try assertKeyOrder(json, ["\"additionalProperties\"", "\"properties\"", "\"required\"", "\"type\":\"object\""])
    }

    @Test
    func `Completions request builder emits identical bytes for identical input`() throws {
        let builder = RemoteCompletionsChatRequestBuilder(baseURL: "https://example.invalid", path: "/v1/chat/completions", apiKey: nil, additionalHeaders: [:])
        try assertStableRequest { try builder.makeRequest(body: makeBody(), additionalField: ["provider": "openrouter"]) }
    }

    @Test
    func `Responses request builder emits identical bytes for identical input`() throws {
        let chatBody = makeBody()
        let body = ResponsesRequestTransformer().makeRequestBody(from: chatBody, model: chatBody.model ?? "test-model", stream: false)
        let builder = RemoteResponsesRequestBuilder(baseURL: "https://example.invalid", path: "/v1/responses", apiKey: nil, additionalHeaders: [:])
        try assertStableRequest { try builder.makeRequest(body: body, additionalField: ["provider": "openrouter"]) }
    }

    private func assertKeyOrder(_ json: String, _ keys: [String]) throws {
        let indices = try keys.map { try #require(json.range(of: $0)).lowerBound }
        for (lhs, rhs) in zip(indices, indices.dropFirst()) {
            #expect(lhs < rhs)
        }
    }

    private func assertStableRequest(_ build: () throws -> URLRequest) throws {
        let firstReq = try build(), secondReq = try build()
        let first = try #require(firstReq.httpBody), second = try #require(secondReq.httpBody)
        #expect(first == second)
    }

    private func makeBody(includeRequired: Bool = false) -> ChatRequestBody {
        var addParams: [String: AnyCodingValue] = [
            "type": "object", "additionalProperties": false,
            "properties": .object(["title": .object(["type": "string"]), "start_date": .object(["type": "string"]), "end_date": .object(["type": "string"]), "all_day": .object(["type": "boolean"])]),
        ]
        if includeRequired {
            addParams["required"] = .array(["title", "start_date"])
        }
        return ChatRequestBody(
            model: "test-model", messages: [.user(content: .text("hi"))],
            tools: [
                .function(name: "add_calendar_event", description: "Adds a calendar event.", parameters: addParams, strict: nil),
                .function(
                    name: "query_calendar_events", description: "Queries calendar events.",
                    parameters: ["type": "object", "additionalProperties": false, "properties": .object(["start_date": .object(["type": "string"]), "end_date": .object(["type": "string"]), "include_all_day_events": .object(["type": "boolean"])])],
                    strict: nil
                ),
            ]
        )
    }
}
