@testable import ChatClientKit
import Foundation
import Testing

struct RemoteResponsesClientUnitTests {
    private static let addedAssistantMessage = #"{"type":"response.output_item.added","output_index":0,"item":{"id":"msg_1","type":"message","role":"assistant","content":[]}}"#

    // MARK: - Request Encoding

    @Test
    func `Builds responses payload from chat request`() throws {
        let client = TestHelpers.makeMockResponsesClient(additionalHeaders: ["X-Test": "value"], additionalBodyField: ["foo": "bar"])
        let body = ChatRequestBody(messages: [
            .system(content: .text(" guide ")),
            .user(content: .text(" hi ")),
            .tool(content: .text("tool result"), toolCallID: "call-1"),
        ])

        let request = try client.makeURLRequest(body: client.resolve(body: body, stream: false))
        #expect(request.url?.absoluteString == "https://example.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(request.value(forHTTPHeaderField: "X-Test") == "value")

        let json = try TestHelpers.jsonObject(from: request)
        #expect(json["model"] as? String == "gpt-resp")
        #expect(json["stream"] as? Bool == false)
        #expect(json["foo"] as? String == "bar")
        #expect((json["instructions"] as? String)?.contains("guide") == true)

        let input = try #require(json["input"] as? [[String: Any]])
        #expect(input.count >= 2)

        let user = try #require(input.first { $0["role"] as? String == "user" })
        #expect(user["type"] as? String == "message")
        let firstContent = try #require((user["content"] as? [[String: Any]])?.first)
        #expect(firstContent["type"] as? String == "input_text")
        #expect(firstContent["text"] as? String == " hi ")

        let toolOutput = try #require(input.first { $0["type"] as? String == "function_call_output" })
        #expect(toolOutput["call_id"] as? String == "call-1")
        #expect(toolOutput["output"] as? String == "tool result")
    }

    @Test
    func `Encodes tools using responses schema`() throws {
        let client = TestHelpers.makeMockResponsesClient()
        let body = ChatRequestBody(
            messages: [.user(content: .text("hi"))],
            tools: [.function(
                name: "search", description: "Searches the index",
                parameters: ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"]],
                strict: true
            )]
        )

        let json = try TestHelpers.jsonObject(from: client.makeURLRequest(body: client.resolve(body: body, stream: false)))
        let tools = try #require(json["tools"] as? [[String: Any]])
        #expect(tools.count == 1)
        let tool = try #require(tools.first)
        #expect(tool["type"] as? String == "function")
        #expect(tool["name"] as? String == "search")
        #expect(tool["description"] as? String == "Searches the index")
        #expect(tool["strict"] as? Bool == true)
        #expect(tool["function"] == nil)

        let params = try #require(tool["parameters"] as? [String: Any])
        #expect(params["type"] as? String == "object")
        let properties = try #require(params["properties"] as? [String: Any])
        #expect((properties["query"] as? [String: Any])?["type"] as? String == "string")
        #expect(params["required"] as? [String] == ["query"])
    }

    @Test
    func `Includes assistant tool calls in responses payload`() throws {
        let client = TestHelpers.makeMockResponsesClient()
        let body = ChatRequestBody(messages: [
            .assistant(content: nil, toolCalls: [.init(id: "call-1", function: .init(name: "do_calc", arguments: #"{"v":1}"#))]),
            .tool(content: .text("result text"), toolCallID: "call-1"),
        ])

        let json = try TestHelpers.jsonObject(from: client.makeURLRequest(body: client.resolve(body: body, stream: false)))
        let input = try #require(json["input"] as? [[String: Any]])
        #expect(input.count >= 2)

        let functionCall = try #require(input.first { $0["type"] as? String == "function_call" })
        let functionCallID = try #require(functionCall["id"] as? String)
        #expect(functionCall["call_id"] as? String == "call-1")
        #expect(functionCall["name"] as? String == "do_calc")
        #expect(functionCall["arguments"] as? String == #"{"v":1}"#)
        #expect(functionCallID.hasPrefix("fc_") && functionCallID != "call-1")

        let tool = try #require(input.first { $0["type"] as? String == "function_call_output" })
        let toolOutputID = try #require(tool["id"] as? String)
        #expect(tool["call_id"] as? String == "call-1")
        #expect(tool["output"] as? String == "result text")
        #expect(toolOutputID.hasPrefix("fco_") && toolOutputID != "call-1")
    }

    // MARK: - Non-Streaming Decoder & Errors

    struct DecodeCase: Sendable { let label: String, json: String; var text: String = "", tools: [ToolRequest] = [] }

    static let decodeCases: [DecodeCase] = [
        .init(label: "function-only", json: #"{"output":[{"type":"function_call","call_id":"call_only","name":"only_tool","arguments":"{\"ready\":true}"}]}"#, tools: [.init(id: "call_only", name: "only_tool", args: #"{"ready":true}"#)]),
        .init(label: "multiple interleaved", json: #"{"id":"resp_2","created_at":1234,"model":"gpt-resp","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"First"}]},{"type":"function_call","id":"call_1","name":"do_first","arguments":"{\"foo\":1}"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Second"}]},{"type":"function_call","id":"call_2","name":"do_second","arguments":"{\"bar\":2}"}]}"#, text: "FirstSecond", tools: [.init(id: "call_1", name: "do_first", args: #"{"foo":1}"#), .init(id: "call_2", name: "do_second", args: #"{"bar":2}"#)]),
        .init(label: "unsupported modalities", json: #"{"id":"resp_3","created_at":1234,"model":"gpt-resp","output":[{"type":"message","role":"assistant","content":[{"type":"output_audio"},{"type":"output_image","text":"diagram"}]}]}"#, text: "[AUDIO]diagram"),
        .init(label: "ignores echoed user", json: #"{"id":"resp_echo","created_at":1234,"model":"gpt-resp","output":[{"type":"message","role":"user","content":[{"type":"input_text","text":"What is 2+3?"}]},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"2 + 3 is 5."}]}]}"#, text: "2 + 3 is 5."),
        .init(label: "nested tool_call", json: #"{"output":[{"type":"tool_call","id":"call_obj","call_id":"tool_call_1","function":{"name":"lookup_weather","arguments":"{\"city\":\"Paris\"}"}}]}"#, tools: [.init(id: "tool_call_1", name: "lookup_weather", args: #"{"city":"Paris"}"#)]),
        .init(label: "refusal", json: #"{"id":"resp_refusal","created_at":1234,"model":"gpt-resp","output":[{"type":"message","role":"assistant","content":[{"type":"refusal","text":"I cannot help with that."}]}]}"#, text: "I cannot help with that."),
        .init(label: "stop-only", json: #"{"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Answer"}]}]}"#, text: "Answer"),
        .init(label: "text + tool call", json: #"{"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Next do:"}]},{"type":"function_call","id":"call_x","name":"do_next","arguments":"{\"x\":1}"}]}"#, text: "Next do:", tools: [.init(id: "call_x", name: "do_next", args: #"{"x":1}"#)]),
    ]

    @Test(arguments: decodeCases)
    func `Decodes non-streaming responses output variants`(_ testCase: DecodeCase) throws {
        let response = try decode(testCase.json)
        #expect(response.text == testCase.text)
        #expect(response.tools == testCase.tools)
    }

    @Test
    func `Error extractor flags non-success string status`() throws {
        let error = try #require(RemoteResponsesErrorExtractor().extractError(from: Data(#"{"status":"failed","message":"boom"}"#.utf8)))
        #expect(error.localizedDescription.contains("boom"))
    }

    // MARK: - Streaming

    @Test
    func `Streaming emits text deltas and tool calls`() async throws {
        let client = TestHelpers.makeMockResponsesClient(events: TestHelpers.sseEvents(from: [
            Self.addedAssistantMessage,
            #"{"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"delta":"Hi"}"#,
            #"{"type":"response.output_text.done","item_id":"msg_1","output_index":0,"text":"Hi"}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"call_1","name":"calc","delta":"{"}"#,
            #"{"type":"response.function_call_arguments.done","item_id":"call_1","name":"calc","arguments":"{\"v\":1}"}"#,
            #"{"type":"response.completed"}"#,
        ]))
        let chunks = try await TestHelpers.collectChunks(from: client.streamingChat(body: ChatRequestBody(messages: [.user(content: .text("hi"))])))

        #expect(client.collectedErrors == nil)
        #expect(chunks.compactMap(\.textValue) == ["Hi"])
        #expect(chunks.compactMap(\.toolValue) == [.init(id: "call_1", name: "calc", args: #"{"v":1}"#)])

        let capturedRequest = try #require(client.mockEventFactory?.lastRequest)
        #expect(capturedRequest.url?.absoluteString == "https://example.com/v1/responses")
        let bodyJSON = try TestHelpers.jsonObject(from: capturedRequest)
        #expect(bodyJSON["stream"] as? Bool == true)
    }

    struct StreamContentCase: Sendable { let label: String, payloads: [String], expected: [ChatResponseChunk] }

    static let streamContentCases: [StreamContentCase] = [
        .init(label: "stop chunk dedup", payloads: [addedAssistantMessage, #"{"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"delta":"Hi"}"#, #"{"type":"response.output_text.done","item_id":"msg_1","output_index":0,"text":"Hi"}"#], expected: [.text("Hi")]),
        .init(label: "content_part.done dedup", payloads: [addedAssistantMessage, #"{"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"delta":"Hi"}"#, #"{"type":"response.content_part.done","item_id":"msg_1","output_index":0,"part":{"type":"output_text","text":"Hi"}}"#, #"{"type":"response.output_text.done","item_id":"msg_1","output_index":0,"text":"Hi"}"#], expected: [.text("Hi")]),
        .init(label: "done text fallback", payloads: [addedAssistantMessage, #"{"type":"response.output_text.done","item_id":"msg_1","output_index":0,"text":"Hola"}"#], expected: [.text("Hola")]),
        .init(label: "refusal.done", payloads: [addedAssistantMessage, #"{"type":"response.refusal.done","item_id":"msg_1","output_index":0,"refusal":"nope"}"#], expected: [.text("nope")]),
        .init(label: "reasoning_text.done", payloads: [addedAssistantMessage, #"{"type":"response.reasoning_text.done","item_id":"msg_1","output_index":0,"text":"final chain"}"#], expected: [.reasoning("final chain")]),
    ]

    @Test(arguments: streamContentCases)
    func `Streaming handles text deduplication, fallback, refusal, and reasoning`(_ testCase: StreamContentCase) async throws {
        let chunks = try await TestHelpers.streamResponsesChunks(payloads: testCase.payloads)
        #expect(chunks == testCase.expected)
    }

    @Test
    func `Streaming emits error when response fails`() async throws {
        let client = TestHelpers.makeMockResponsesClient(events: TestHelpers.sseEvents(from: [
            #"{"type":"response.failed","response":{"status":"failed","error":{"message":"boom"}}}"#,
        ]))
        _ = try await TestHelpers.collectChunks(from: client.streamingChat(body: ChatRequestBody(messages: [.user(content: .text("hi"))])))
        #expect(client.collectedErrors?.contains("boom") == true)
    }

    @Test
    func `Streaming emits text and tool calls from multiple output items`() async throws {
        let chunks = try await TestHelpers.streamResponsesChunks(payloads: [
            #"{"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}"#,
            #"{"type":"response.in_progress","response":{"id":"resp_1","status":"in_progress"}}"#,
            Self.addedAssistantMessage,
            #"{"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"delta":"Calling tool"}"#,
            #"{"type":"response.output_text.done","item_id":"msg_1","output_index":0,"text":"Calling tool"}"#,
            #"{"type":"response.output_item.done","output_index":0,"item":{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"output_text","text":"Calling tool"}]}}"#,
            #"{"type":"response.output_item.added","output_index":1,"item":{"id":"call_1","type":"function_call","name":"search","call_id":"call_1"}}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"call_1","output_index":1,"delta":"{\"q\":"}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"call_1","output_index":1,"delta":"\"test\"}"}"#,
            #"{"type":"response.function_call_arguments.done","item_id":"call_1","output_index":1,"name":"search","arguments":"{\"q\":\"test\"}"}"#,
            #"{"type":"response.output_item.done","output_index":1,"item":{"id":"call_1","type":"function_call","name":"search","call_id":"call_1","arguments":"{\"q\":\"test\"}"}}"#,
            #"{"type":"response.completed","response":{"id":"resp_1","status":"completed"}}"#,
        ])

        let response = ChatResponse(chunks: chunks)
        #expect(response.text == "Calling tool")
        #expect(response.tools == [.init(id: "call_1", name: "search", args: #"{"q":"test"}"#)])
    }

    struct StreamToolCase: Sendable { let label: String, payloads: [String], expectedID: String }

    static let streamToolCases: [StreamToolCase] = [
        .init(label: "tool_call item", payloads: [#"{"type":"response.output_item.added","output_index":0,"item":{"id":"call_1","type":"tool_call","call_id":"tool_call_1","function":{"name":"search","arguments":"{\"q\":\"test\"}"}}}"#, #"{"type":"response.tool_call_arguments.done","item_id":"tool_call_1","output_index":0,"name":"search","arguments":"{\"q\":\"test\"}"}"#], expectedID: "tool_call_1"),
        .init(label: "item_id merged with call_id", payloads: [#"{"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":0,"name":"search","arguments":"{\"q\":\"test\"}"}"#, #"{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_1","name":"search"}}"#], expectedID: "call_1"),
        .init(label: "output_item.done only", payloads: [#"{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_1","type":"function_call","call_id":"call_1","name":"search","arguments":"{\"q\":\"test\"}"}}"#], expectedID: "call_1"),
    ]

    @Test(arguments: streamToolCases)
    func `Streaming collects tool call variants`(_ testCase: StreamToolCase) async throws {
        let chunks = try await TestHelpers.streamResponsesChunks(payloads: testCase.payloads)
        #expect(ChatResponse(chunks: chunks).tools == [.init(id: testCase.expectedID, name: "search", args: #"{"q":"test"}"#)])
    }

    private func decode(_ json: String) throws -> ChatResponse {
        try ChatResponse(chunks: RemoteResponsesChatResponseDecoder().decodeResponse(from: Data(json.utf8)))
    }
}

/// Regression coverage for FlowDown#248: Responses API expects flat `input_image` parts
/// (`{"type":"input_image","image_url":"<url>","detail":"auto"}`) rather than a nested `image_url` object.
struct ResponsesImageInputEncodingTests {
    private let imageURL = URL(string: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    struct DetailCase: Sendable { let detail: ChatRequestBody.Message.ContentPart.ImageDetail?, expected: String }

    static let detailCases: [DetailCase] = [.init(detail: nil, expected: "auto"), .init(detail: .high, expected: "high")]

    @Test(arguments: detailCases)
    func `Image part encodes flat image_url string with expected detail`(_ testCase: DetailCase) throws {
        let chatBody = ChatRequestBody(messages: [.user(content: .parts([.text("describe this"), .imageURL(imageURL, detail: testCase.detail)]))])
        let body = ResponsesRequestTransformer().makeRequestBody(from: chatBody, model: "gpt-resp", stream: false)
        let json = try TestHelpers.jsonObject(from: JSONEncoder.stableRequestEncoder.encode(body))
        let input = try #require(json["input"] as? [[String: Any]])
        let user = try #require(input.first { $0["role"] as? String == "user" })
        let content = try #require(user["content"] as? [[String: Any]])
        let part = try #require(content.first { $0["type"] as? String == "input_image" })

        #expect(part["type"] as? String == "input_image")
        let encodedURL = try #require(part["image_url"] as? String)
        #expect(encodedURL == imageURL.absoluteString)
        #expect(part["detail"] as? String == testCase.expected)
        #expect(part["url"] == nil)
    }
}
