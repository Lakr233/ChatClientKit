@testable import ChatClientKit
import Foundation
import FoundationModels
import Testing

/// MCP-style optional tool parameters (`[X, "null"]`) that previously failed Apple Intelligence decoding.
let appleIntelligenceWebSearchParameters: [String: AnyCodingValue] = [
    "type": "object",
    "properties": [
        "query": ["type": "string", "description": "Search query"],
        "include_favicon": ["type": ["boolean", "null"], "description": "Include the favicon URL of each result", "default": false],
        "max_results": ["type": ["integer", "null"], "default": 5],
    ],
    "required": ["query", "include_favicon"],
]
let appleIntelligenceWebSearchTool: ChatRequestBody.Tool = .function(name: "web_search", description: nil, parameters: appleIntelligenceWebSearchParameters, strict: nil)
let appleIntelligenceBrokenTool: ChatRequestBody.Tool = .function(name: "broken", description: nil, parameters: ["type": 42], strict: nil)

struct AppleIntelligenceFunctionTests {
    @Test func `Function initializer parses arguments`() throws {
        let json = #"{"query":"weather","count":3}"#
        let function = ChatRequestBody.Message.ToolCall.Function(name: "tool", arguments: json)
        #expect(function.name == "tool" && function.arguments == json)
        let arguments = try TestHelpers.jsonObject(from: Data(#require(function.arguments).utf8))
        #expect(arguments["query"] as? String == "weather" && arguments["count"] as? Int == 3)
    }

    @Test func `Function initializer handles invalid JSON`() throws {
        let json = "{ invalid json", function = ChatRequestBody.Message.ToolCall.Function(name: "tool", arguments: json)
        let raw = try #require(function.arguments)
        #expect(function.name == "tool" && raw == json)
        #expect(throws: Error.self) { _ = try TestHelpers.jsonObject(from: Data(raw.utf8)) }
    }

    @Test func `Tool call initializer produces function call`() throws {
        let call = ChatCompletionChunk.Choice.Delta.ToolCall(index: nil, id: "call-id", type: "function", function: .init(name: "tool", arguments: #"{"value":42}"#))
        #expect(call.id == "call-id" && call.type == "function" && call.function?.name == "tool")
        let arguments = try TestHelpers.jsonObject(from: Data(#require(call.function?.arguments).utf8))
        #expect(arguments["value"] as? Int == 42)
    }
}

struct AppleIntelligencePromptBuilderTests {
    @Test func `makeInstructions aggregates persona and guidance`() {
        let messages: [ChatRequestBody.Message] = [.system(content: .text("Follow system instructions.")), .developer(content: .text("Developer wants structured output.")), .user(content: .text("Hello"))]
        let result = AppleIntelligencePromptBuilder.makeInstructions(persona: "You are a helpful assistant.", messages: messages, additionalDirectives: ["Please respond in Markdown."])
        for expected in ["You are a helpful assistant.", "Follow system instructions.", "Developer wants structured output.", "Please respond in Markdown."] {
            #expect(result.contains(expected))
        }
    }

    @Test func `makeInstructions separates blocks with a blank line`() {
        #expect(AppleIntelligencePromptBuilder.makeInstructions(persona: "Persona.", messages: [.system(content: .text("System."))], additionalDirectives: ["Directive."]) == "Persona.\n\nSystem.\n\nDirective.")
    }

    @Test func `makePrompt sends the only user message verbatim`() {
        let messages: [ChatRequestBody.Message] = [.system(content: .text("You are a helpful assistant.")), .user(content: .text("今天星期几"))]
        #expect(AppleIntelligencePromptBuilder.makePrompt(from: messages) == "今天星期几" && AppleIntelligencePromptBuilder.makeHistory(from: messages).isEmpty)
    }

    @Test func `makePrompt sends the latest user message without a role label`() {
        let messages: [ChatRequestBody.Message] = [
            .user(content: .text("First question")),
            .assistant(content: .text("First answer"), toolCalls: [.init(id: "call_1", function: .init(name: "lookup", arguments: #"{"query":"weather"}"#))]),
            .tool(content: .text("tool output"), toolCallID: "call_1"),
            .user(content: .text("Latest question"), name: "Alex"),
        ]
        #expect(AppleIntelligencePromptBuilder.makePrompt(from: messages) == "Latest question")
        #expect(AppleIntelligencePromptBuilder.makeHistory(from: messages) == [
            .prompt("First question"), .response("First answer"),
            .toolCalls([.init(id: "call_1", name: "lookup", arguments: #"{"query":"weather"}"#)]),
            .toolOutput(id: "call_1", toolName: "lookup", text: "tool output"),
        ])
    }

    @Test func `Tool round keeps the user question as the prompt and the output in history`() {
        let messages: [ChatRequestBody.Message] = [
            .system(content: .text("You are a helpful assistant.")), .user(content: .text("今天星期几")),
            .assistant(toolCalls: [.init(id: "call_date", function: .init(name: "get_date", arguments: "{}"))]),
            .tool(content: .text("2026-11-11, Wednesday"), toolCallID: "call_date"),
        ]
        #expect(AppleIntelligencePromptBuilder.makePrompt(from: messages) == "今天星期几")
        #expect(AppleIntelligencePromptBuilder.makeHistory(from: messages) == [
            .toolCalls([.init(id: "call_date", name: "get_date", arguments: "{}")]),
            .toolOutput(id: "call_date", toolName: "get_date", text: "2026-11-11, Wednesday"),
        ])
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Session context carries history in the transcript, not the prompt`() throws {
        let body = ChatRequestBody(messages: [.system(content: .text("Be brief.")), .user(content: .text("First question")), .assistant(content: .text("First answer")), .user(content: .text("今天星期几"))])
        let context = try AppleIntelligenceChatClient().makeSessionContext(body: body, persona: "")
        #expect(context.prompt == "今天星期几")
        #expect(context.session.transcript.map(segmentText(of:)) == ["instructions(): Be brief.", "prompt: First question", "response: First answer"])
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Session context exposes the tool output on a tool round`() throws {
        let body = ChatRequestBody(
            messages: [
                .user(content: .text("今天星期几")),
                .assistant(toolCalls: [.init(id: "call_date", function: .init(name: "get_date", arguments: #"{"format":"weekday"}"#))]),
                .tool(content: .text("Wednesday"), toolCallID: "call_date"),
            ],
            tools: [.function(name: "get_date", description: "Current date", parameters: nil, strict: nil)]
        )
        let context = try AppleIntelligenceChatClient().makeSessionContext(body: body, persona: "Persona.")
        #expect(context.prompt == "今天星期几")
        #expect(context.session.transcript.map(segmentText(of:)) == ["instructions(get_date): Persona.", "toolCalls: call_date:get_date", "toolOutput(call_date,get_date): Wednesday"])
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Session context without history keeps the plain instructions session`() throws {
        let body = ChatRequestBody(messages: [.system(content: .text("Be brief.")), .user(content: .text("今天星期几"))])
        let context = try AppleIntelligenceChatClient().makeSessionContext(body: body, persona: "")
        #expect(context.prompt == "今天星期几" && context.session.transcript.map(segmentText(of:)) == ["instructions(): Be brief."])
    }

    @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    private func segmentText(of entry: Transcript.Entry) -> String {
        let join: ([Transcript.Segment]) -> String = { $0.compactMap {
            if case let .text(text) = $0 {
                text.content
            } else {
                nil
            }
        }.joined() }
        return switch entry {
        case let .instructions(instructions): "instructions(\(instructions.toolDefinitions.map(\.name).joined(separator: ","))): \(join(instructions.segments))"
        case let .prompt(prompt): "prompt: \(join(prompt.segments))"
        case let .response(response): "response: \(join(response.segments))"
        case let .toolCalls(calls): "toolCalls: \(calls.map { "\($0.id):\($0.toolName)" }.joined(separator: ","))"
        case let .toolOutput(output): "toolOutput(\(output.id),\(output.toolName)): \(join(output.segments))"
        default: "other"
        }
    }
}

struct AppleIntelligenceStreamStateTests {
    @Test func `Text deltas remain ordered before a captured tool call`() {
        var state = AppleIntelligenceStreamState()
        let request = ToolRequest(id: "call-id", name: "lookup", args: #"{"city":"Paris"}"#)
        let chunks = [state.textChunk(for: "Checking"), state.textChunk(for: "Checking now."), state.toolChunk(for: request)].compactMap { $0 }
        #expect(chunks == [.text("Checking"), .text(" now."), .tool(request)])
    }

    @Test func `Repeated cumulative text does not duplicate output`() {
        var state = AppleIntelligenceStreamState()
        #expect(state.textChunk(for: "Ready") == .text("Ready"))
        #expect(state.textChunk(for: "Ready") == nil)
    }
}

struct AppleIntelligenceToolProxyTests {
    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Tool proxy preserves its schema and captures native arguments`() async throws {
        let proxy = try AppleIntelligenceToolProxy(
            name: "lookupWeather", description: "Fetch latest weather info.",
            parameters: ["type": "object", "properties": ["city": ["type": "string", "description": "City name"]], "required": ["city"], "additionalProperties": false]
        )
        let encodedSchema = try String(decoding: JSONEncoder().encode(proxy.parameters), as: UTF8.self)
        #expect(encodedSchema.contains(#""city""#) && encodedSchema.contains(#""required""#))
        do {
            _ = try await proxy.call(arguments: GeneratedContent(properties: ["city": "Paris"]))
            Issue.record("Expected invocation capture error")
        } catch let AppleIntelligenceToolError.invocationCaptured(request) {
            #expect(request.name == "lookupWeather")
            #expect(try TestHelpers.jsonObject(from: Data(request.args.utf8)) as? [String: String] == ["city": "Paris"])
        } catch { Issue.record("Unexpected error: \(error)") }
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Specific tool choice exposes only the selected function`() throws {
        let body = ChatRequestBody(tools: [.function(name: "weather", description: nil, parameters: nil, strict: nil), .function(name: "calendar", description: nil, parameters: nil, strict: nil)], toolChoice: .function(name: "calendar"))
        #expect(try body.selectedTools().map(\.functionName) == ["calendar"])
        #expect(body.toolChoiceDirective == "Call the calendar tool. Do not answer the user directly.")
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Required tool choice rejects an empty tool list`() {
        let body = ChatRequestBody(toolChoice: .required)
        #expect(throws: Error.self) { _ = try body.selectedTools() }
        #expect(body.toolChoiceDirective == "Call one of the available tools before answering the user.")
    }

    @Test @available(iOS 26.0, macOS 26.0, macCatalyst 26.0, *)
    func `Session context preserves maximum response tokens`() throws {
        let body = ChatRequestBody(messages: [.user(content: .text("Check Paris weather"))], maxCompletionTokens: 48)
        #expect(try AppleIntelligenceChatClient().makeSessionContext(body: body, persona: "").options.maximumResponseTokens == 48)
    }
}

struct AppleIntelligenceIntegrationTests {
    @Test(.enabled(if: TestHelpers.isAppleIntelligenceAvailable)) @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Basic chat completion`() async throws {
        let body = ChatRequestBody(messages: [.system(content: .text("You are a helpful assistant. Keep responses very brief.")), .user(content: .text("Say 'Hello World' and nothing else."))], maxCompletionTokens: 20, temperature: 0.5)
        let response: ChatResponse = try await AppleIntelligenceChatClient().chat(body: body)
        #expect(!response.text.isEmpty)
    }

    @Test(.enabled(if: TestHelpers.isAppleIntelligenceAvailable)) @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Streaming chat completion`() async throws {
        let body = ChatRequestBody(messages: [.system(content: .text("You are a helpful assistant.")), .user(content: .text("Count from 1 to 5 with spaces between numbers."))], maxCompletionTokens: 50, temperature: 0.3)
        let chunks = try await TestHelpers.collectChunks(from: AppleIntelligenceChatClient().streamingChat(body: body))
        let texts = chunks.compactMap(\.textValue)
        #expect(chunks.allSatisfy { $0.toolValue == nil } && !texts.isEmpty && !texts.joined().isEmpty)
    }

    @Test(.enabled(if: TestHelpers.isAppleIntelligenceAvailable)) @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Tool call generation`() async throws {
        let body = ChatRequestBody(messages: [.system(content: .text("You are a helpful assistant with access to tools.")), .user(content: .text("What's the weather in Tokyo?"))], maxCompletionTokens: 100, temperature: 0.5, tools: [TestHelpers.weatherTool], toolChoice: .function(name: "get_weather"))
        let chunks = try await TestHelpers.collectChunks(from: AppleIntelligenceChatClient().streamingChat(body: body))
        let toolIndex = try #require(chunks.firstIndex { $0.toolValue != nil })
        #expect(chunks[toolIndex].toolValue?.name == "get_weather" && chunks[(toolIndex + 1)...].isEmpty)
    }
}

struct AppleIntelligenceJSONSchemaSanitizerTests {
    struct SanitizeCase: Sendable {
        let json: String?, required: [String], propertyTypes: [String: String]
        var rootType: String? = nil, descriptions: [String: String] = [:], enums: [String: [String]] = [:], absentRootKeys: [String] = [], absentPropertyKeys: [String: String] = [:]
    }

    static let sanitizeCases: [SanitizeCase] = [
        .init(json: #"{"type":"object","properties":{"a":{"type":["string","null"]},"b":{"type":"string"}},"required":["a","b"]}"#, required: ["b"], propertyTypes: ["a": "string"]),
        .init(json: nil, required: ["query"], propertyTypes: ["include_favicon": "boolean", "max_results": "integer"], descriptions: ["include_favicon": "Include the favicon URL of each result"]),
        .init(json: #"{"type":"object","properties":{"v":{"type":["number","string"]}},"required":["v"]}"#, required: ["v"], propertyTypes: ["v": "number"]),
        .init(json: #"{"type":"object","properties":{"limit":{"anyOf":[{"type":"integer","minimum":1},{"type":"null"}],"description":"Max"},"mode":{"oneOf":[{"type":"null"},{"type":"string","enum":["fast","slow"]}]}},"required":["limit","mode"]}"#, required: [], propertyTypes: ["limit": "integer"], descriptions: ["limit": "Max"], enums: ["mode": ["fast", "slow"]], absentPropertyKeys: ["limit": "anyOf", "mode": "oneOf"]),
        .init(json: #"{"properties":{"q":{"type":"string"}},"required":["q","ghost"],"$schema":"https://json-schema.org/draft/2020-12/schema"}"#, required: ["q"], propertyTypes: [:], rootType: "object", absentRootKeys: ["$schema"]),
    ]

    private func property(_ schema: [String: Any], _ name: String) -> [String: Any] {
        (schema["properties"] as? [String: Any])?[name] as? [String: Any] ?? [:]
    }

    @Test(arguments: sanitizeCases) func `Sanitizer normalizes nullable types, unions, required lists, and metadata`(_ testCase: SanitizeCase) throws {
        let input = try testCase.json.map { try TestHelpers.jsonObject(from: Data($0.utf8)) } ?? appleIntelligenceWebSearchParameters.untypedDictionary
        let schema = AppleIntelligenceJSONSchemaSanitizer.sanitize(input)
        if let rootType = testCase.rootType {
            #expect(schema["type"] as? String == rootType)
        }
        #expect(schema["required"] as? [String] == testCase.required)
        for key in testCase.absentRootKeys {
            #expect(schema[key] == nil)
        }
        for (name, type) in testCase.propertyTypes {
            #expect(property(schema, name)["type"] as? String == type)
        }
        for (name, description) in testCase.descriptions {
            #expect(property(schema, name)["description"] as? String == description)
        }
        for (name, values) in testCase.enums {
            #expect(property(schema, name)["enum"] as? [String] == values)
        }
        for (name, key) in testCase.absentPropertyKeys {
            #expect(property(schema, name)[key] == nil)
        }
    }

    @Test func `Nested objects and array items are sanitized`() throws {
        let json = #"{"type":"object","properties":{"filters":{"type":["object","null"],"properties":{"tags":{"type":"array","items":{"type":["string","null"]}},"site":{"type":["string","null"]}},"required":["tags","site"]}},"required":["filters"]}"#
        let schema = try AppleIntelligenceJSONSchemaSanitizer.sanitize(TestHelpers.jsonObject(from: Data(json.utf8)))
        let filters = property(schema, "filters")
        #expect(filters["type"] as? String == "object" && filters["required"] as? [String] == ["tags"] && schema["required"] as? [String] == [])
        #expect((property(filters, "tags")["items"] as? [String: Any])?["type"] as? String == "string")
    }
}

struct AppleIntelligenceToolSchemaDecodingTests {
    struct DecodeCase: Sendable {
        let name: String, description: String?, json: String?
        var listedProperties: [String] = [], requiredInFirst: [String]? = nil
    }

    static let decodeCases: [DecodeCase] = [
        .init(name: "web_search", description: "Search the web", json: nil, listedProperties: ["include_favicon"], requiredInFirst: ["query"]),
        .init(name: "nested", description: nil, json: #"{"type":"object","properties":{"filters":{"type":["object","null"],"description":"Filters","properties":{"tags":{"type":"array","items":{"type":["string","null"]}},"limit":{"anyOf":[{"type":"integer"},{"type":"null"}]},"mode":{"type":"string","enum":["fast","slow"]}},"required":["tags"]},"urls":{"type":["array","null"],"items":{"type":"string"}}},"required":["filters"]}"#, listedProperties: ["tags", "urls"]),
        .init(name: "annotated", description: nil, json: #"{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{"url":{"type":"string","format":"uri","default":"https://example.com","examples":["https://a.b"]},"depth":{"type":"integer","minimum":0,"maximum":3,"default":1},"ratio":{"type":"number","exclusiveMinimum":0},"tags":{"type":"array","items":{"type":"string"},"minItems":0,"maxItems":5}},"required":["url"],"additionalProperties":false}"#),
    ]

    /// Finds the object schema that lists `property`, wherever the encoder put it.
    private func objectSchema(listing property: String, in value: Any) -> [String: Any]? {
        if let object = value as? [String: Any] {
            if let properties = object["properties"] as? [String: Any], properties[property] != nil {
                return object
            }
            return object.values.lazy.compactMap { objectSchema(listing: property, in: $0) }.first
        }
        return (value as? [Any])?.lazy.compactMap { objectSchema(listing: property, in: $0) }.first
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `GenerationSchema rejects a raw type array, the reported failure`() throws {
        let data = try JSONSerialization.data(withJSONObject: ["type": "object", "title": "ToolArguments", "properties": ["include_favicon": ["type": ["boolean", "null"]]], "x-order": ["include_favicon"], "required": [String](), "additionalProperties": false] as [String: Any])
        #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(GenerationSchema.self, from: data) }
    }

    @Test(arguments: decodeCases) @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `Sanitized tool schemas decode into GenerationSchema`(_ testCase: DecodeCase) throws {
        let parameters = try testCase.json.map { try JSONDecoder().decode([String: AnyCodingValue].self, from: Data($0.utf8)) } ?? appleIntelligenceWebSearchParameters
        let proxy = try AppleIntelligenceToolProxy(name: testCase.name, description: testCase.description, parameters: parameters)
        guard !testCase.listedProperties.isEmpty else { return }
        let encoded = try TestHelpers.jsonObject(from: JSONEncoder().encode(proxy.parameters))
        for (index, property) in testCase.listedProperties.enumerated() {
            let object = try #require(objectSchema(listing: property, in: encoded))
            if index == 0, let required = testCase.requiredInFirst {
                #expect(object["required"] as? [String] == required)
            }
        }
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `A tool whose schema still fails is skipped and the rest survive`() throws {
        let tools: [ChatRequestBody.Tool] = [appleIntelligenceWebSearchTool, appleIntelligenceBrokenTool, .function(name: "noop", description: nil, parameters: nil, strict: nil)]
        let conversion = try AppleIntelligenceToolProxy.makeProxies(from: tools, toolChoice: .auto)
        #expect(conversion.tools.map(\.name) == ["web_search", "noop"] && conversion.skipped.map(\.name) == ["broken"])
    }

    @Test @available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
    func `A forced tool that can't be converted still fails the request`() {
        #expect(throws: DecodingError.self) { _ = try AppleIntelligenceToolProxy.makeProxies(from: [appleIntelligenceBrokenTool], toolChoice: .function(name: "broken")) }
    }

    @Test @available(iOS 26.0, macOS 26.0, macCatalyst 26.0, *)
    func `On-device session is created when one tool is unusable`() throws {
        let body = ChatRequestBody(messages: [.user(content: .text("Search the web"))], tools: [appleIntelligenceWebSearchTool, appleIntelligenceBrokenTool])
        #expect(try AppleIntelligenceChatClient().makeSessionContext(body: body, persona: "").prompt == "Search the web")
    }
}
