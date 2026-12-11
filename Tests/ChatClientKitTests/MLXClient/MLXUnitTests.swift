@testable import ChatClientKit
import CoreImage
import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM
import Testing

private func makeInput(kind: MLXModelKind = .llm, messages: [ChatRequestBody.Message], tools: [ChatRequestBody.Tool]? = nil, toolChoice: ChatRequestBody.ToolChoice? = nil) throws -> UserInput {
    try MLXChatClient(url: URL(fileURLWithPath: "/tmp/model"), preferredKind: kind).userInput(body: .init(messages: messages, tools: tools, toolChoice: toolChoice))
}

struct MLXLocalModelAPITests {
    @Test
    func `Specific tool choice filters schemas and augments system instructions`() throws {
        let input = try makeInput(
            messages: [.developer(content: .text("Follow application policy.")), .user(content: .text("Check my calendar."))],
            tools: [.function(name: "weather", description: nil, parameters: nil, strict: nil), .function(name: "calendar", description: nil, parameters: nil, strict: nil)],
            toolChoice: .function(name: "calendar")
        )
        let tools = try #require(input.tools)
        let function = try #require(tools.first?["function"] as? [String: any Sendable])
        let system = try #require(DefaultMessageGenerator().generate(from: input).first)
        #expect(tools.count == 1)
        #expect(function["name"] as? String == "calendar")
        #expect(system["role"] as? String == "system")
        #expect((system["content"] as? String)?.contains("Follow application policy.") == true)
        #expect((system["content"] as? String)?.contains("Call the calendar tool") == true)
    }

    @Test
    func `Tool history uses structured arguments and correlates result name`() throws {
        let input = try makeInput(messages: [
            .assistant(toolCalls: [.init(id: "call-1", function: .init(name: "weather", arguments: #"{"city":"Paris","days":2}"#))]),
            .tool(content: .text("sunny"), toolCallID: "call-1"),
            .user(content: .text("Summarize it.")),
        ])
        let messages = DefaultMessageGenerator().generate(from: input)
        let calls = try #require(messages.first?["tool_calls"] as? [[String: any Sendable]])
        let function = try #require(calls.first?["function"] as? [String: any Sendable])
        let arguments = try #require(function["arguments"] as? [String: any Sendable])
        let result = try #require(messages.dropFirst().first)
        #expect(arguments["city"] as? String == "Paris")
        #expect(arguments["days"] as? Int == 2)
        #expect(result["name"] as? String == "weather")
        #expect(result["tool_call_id"] as? String == "call-1")
    }

    @Test
    func `Mistral tool call is emitted at EOS after preceding text`() throws {
        let processor = ToolCallProcessor(format: .mistral)
        let generated = ChatCompletionChunk(choices: [.init(delta: .init(content: #"Checking first. [TOOL_CALLS]weather[ARGS]{"city":"Paris"}"#))])
        let streamed = responseChunks(from: generated, toolProcessor: processor)
        let finished = processor.processEOSOutputs().compactMap(responseChunk)
        #expect(streamed == [.text("Checking first. ")])
        let request = try #require(finished.first?.toolValue)
        #expect(request.name == "weather")
        #expect(request.args == #"{"city":"Paris"}"#)
    }

    @Test
    func `Single Mistral tool recovers bare EOS arguments`() throws {
        let (streamed, finished) = runMistralBareJSON(toolChoice: .function(name: "weather"), content: #"{"city":"Paris"}"#)
        #expect(streamed.isEmpty)
        let request = try #require(finished.first?.toolValue)
        #expect(request.name == "weather")
        #expect(request.args == #"{"city":"Paris"}"#)
    }

    @Test
    func `Automatic Mistral choice preserves bare JSON as response text`() {
        let (streamed, finished) = runMistralBareJSON(toolChoice: .auto, content: #"{"answer":"Paris"}"#)
        #expect(streamed == [.text(#"{"answer":"Paris"}"#)])
        #expect(finished.isEmpty)
    }

    @Test
    func `Qwen XML call stays ordered after reasoning and response text`() throws {
        let processor = ToolCallProcessor(format: .xmlFunction)
        let generated = ChatCompletionChunk(choices: [.init(delta: .init(content: "I will check. <tool_call><function=weather><parameter=city>Paris</parameter></function></tool_call>", reasoningContent: "The request needs current data."))])
        let chunks = responseChunks(from: generated, toolProcessor: processor)
        #expect(chunks.first == .reasoning("The request needs current data."))
        #expect(chunks.dropFirst().first == .text("I will check. "))
        let request = try #require(chunks.last?.toolValue)
        #expect(request.name == "weather")
        #expect(request.args == #"{"city":"Paris"}"#)
    }

    @Test(arguments: [
        ("<start_function_call>", ToolCallFormat.gemma),
        ("[TOOL_CALLS]name[ARGS]{}", ToolCallFormat.mistral),
        ("<tool_call><function=name><parameter=value>", ToolCallFormat.xmlFunction),
        ("<|tool_call_start|>", ToolCallFormat.lfm2),
        ("<tool_call>{\"name\":\"tool\"}</tool_call>", ToolCallFormat.json),
    ])
    func `Tool format is derived from the model chat template`(marker: String, expected: ToolCallFormat) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try marker.write(to: directory.appendingPathComponent("chat_template.jinja"), atomically: true, encoding: .utf8)
        #expect(MLXToolCallFormatDetector.detect(in: directory) == expected)
    }

    @Test
    func `Generation parameters clamp unsafe values`() {
        let client = MLXChatClient(url: URL(fileURLWithPath: "/tmp/model"))
        let high = client.generateParameters(body: .init(maxCompletionTokens: 0, temperature: .infinity))
        let low = client.generateParameters(body: .init(temperature: -1))
        #expect(high.maxTokens == 1)
        #expect(high.temperature == 0.6)
        #expect(low.temperature == 0)
    }

    @Test
    func `Selected MLX validation model is registered and xmlFunction tool format is available`() {
        let modelID = "mlx-community/Qwen3.5-2B-4bit"
        let configuration = LLMRegistry.shared.configuration(id: modelID)
        #expect(configuration.name == modelID)
        #expect(LLMRegistry.shared.contains(id: modelID))
        #expect(ToolCallFormat.allCases.contains(.xmlFunction))
    }

    private func runMistralBareJSON(toolChoice: ChatRequestBody.ToolChoice, content: String) -> ([ChatResponseChunk], [ChatResponseChunk]) {
        var stream = MLXToolStreamState(format: .mistral, tools: [["type": "function", "function": ["name": "weather"] as [String: any Sendable]]], toolChoice: toolChoice)
        return (stream.process(ChatCompletionChunk(choices: [.init(delta: .init(content: content))])), stream.finish())
    }
}

struct MLXVisionInputTests {
    struct InputCase: Sendable {
        let name: String
        var kind: MLXModelKind = .vlm
        let messages: [ChatRequestBody.Message]
        let expectedContents: [String]
        let expectedImageCounts: [Int]
    }

    static let inputCases: [InputCase] = {
        let image = TestHelpers.createTestImageDataURL()
        return [
            .init(name: "vlm text-only", messages: [.system(content: .text("Answer briefly.")), .user(content: .text("Hello"))], expectedContents: ["Answer briefly.", "Hello"], expectedImageCounts: [0, 0]),
            .init(name: "vlm multipart text and image", messages: [.user(content: .parts([.text("Describe this image."), .imageURL(image), .text("Be concise.")]))], expectedContents: ["Describe this image.\nBe concise."], expectedImageCounts: [1]),
            .init(name: "vlm image-only before text", messages: [.user(content: .parts([.imageURL(image)])), .user(content: .text("What is in the image?"))], expectedContents: ["", "What is in the image?"], expectedImageCounts: [1, 0]),
            .init(name: "vlm two images in one message", messages: [.user(content: .parts([.text("Compare these images."), .imageURL(image), .imageURL(image)]))], expectedContents: ["Compare these images."], expectedImageCounts: [2]),
            .init(name: "llm discards images in multipart", kind: .llm, messages: [.user(content: .parts([.text("Use the existing description."), .imageURL(image), .text("Answer briefly.")]))], expectedContents: ["Use the existing description.\nAnswer briefly."], expectedImageCounts: [0]),
        ]
    }()

    @Test(arguments: inputCases)
    func `Vision and text-only input matrices preserve message structure and placeholders`(_ testCase: InputCase) throws {
        let input = try makeInput(kind: testCase.kind, messages: testCase.messages)
        let messages = try chatMessages(from: input)
        let totalImages = testCase.expectedImageCounts.reduce(0, +)
        #expect(messages.map(\.content) == testCase.expectedContents)
        #expect(messages.map(\.images.count) == testCase.expectedImageCounts)
        #expect(input.images.count == totalImages)
        if testCase.kind == .vlm {
            #expect(try imagePlaceholderCount(in: input) == totalImages)
        }
    }

    @Test
    func `Multiple image turns preserve frame order across text follow-ups`() throws {
        let firstImage = TestHelpers.createTestImageDataURL(width: 80, height: 80)
        let secondImage = TestHelpers.createTestImageDataURL(width: 120, height: 80)
        let input = try makeInput(kind: .vlm, messages: [
            .user(content: .parts([.imageURL(firstImage), .text("First image")])),
            .assistant(content: .text("It is red.")),
            .user(content: .parts([.text("Compare this one"), .imageURL(secondImage)])),
            .assistant(content: .text("It is wider.")),
            .user(content: .text("Summarize the differences.")),
        ])
        let messages = try chatMessages(from: input)
        let widths = try input.images.map { try $0.asCIImage().extent.width }
        #expect(messages.map(\.images.count) == [1, 0, 1, 0, 0])
        #expect(widths == [80, 120])
        #expect(try imagePlaceholderCount(in: input) == input.images.count)
    }

    @Test
    func `Vision message rendering preserves tool-call IDs and structured arguments`() throws {
        let imageURL = TestHelpers.createTestImageDataURL()
        let input = try makeInput(kind: .vlm, messages: [
            .user(content: .parts([.imageURL(imageURL), .text("Look this up.")])),
            .assistant(content: .text("Checking."), toolCalls: [.init(id: "call-1", function: .init(name: "lookup", arguments: #"{"query":"red rectangle"}"#))]),
            .tool(content: .text("A red rectangle"), toolCallID: "call-1"),
            .user(content: .text("Summarize.")),
        ])
        let messages = Qwen3VLMessageGenerator().generate(from: input)
        try #require(messages.count == 4)
        let calls = try #require(messages[1]["tool_calls"] as? [[String: any Sendable]])
        let function = try #require(calls.first?["function"] as? [String: any Sendable])
        let arguments = try #require(function["arguments"] as? [String: any Sendable])
        #expect(calls.first?["id"] as? String == "call-1")
        #expect(function["name"] as? String == "lookup")
        #expect(arguments["query"] as? String == "red rectangle")
        #expect(messages[2]["tool_call_id"] as? String == "call-1")
        #expect(messages[2]["name"] as? String == "lookup")
        #expect(try imagePlaceholderCount(in: input) == 1)
    }

    private func chatMessages(from input: UserInput) throws -> [Chat.Message] {
        guard case let .chat(messages) = input.prompt else { throw StubTestError("Expected structured chat prompt") }
        return messages
    }

    private func imagePlaceholderCount(in input: UserInput) throws -> Int {
        try Qwen3VLMessageGenerator().generate(from: input).reduce(0) { count, message in
            let parts = try #require(message["content"] as? [[String: String]])
            return count + parts.filter { $0["type"] == "image" }.count
        }
    }
}
