@testable import ChatClientKit
import Foundation
import OSLog
import Testing

private func openRouterStream(_ body: ChatRequestBody) async throws -> [ChatResponseChunk] {
    try await TestHelpers.collectChunks(from: TestHelpers.makeOpenRouterClient().streamingChat(body: body))
}

private func openRouterText(_ body: ChatRequestBody, streaming: Bool) async throws -> String {
    if streaming {
        return try await openRouterStream(body).compactMap(\.textValue).joined()
    }
    return try await TestHelpers.makeOpenRouterClient().chat(body: body).text
}

struct RemoteCompletionsChatClientBasicTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let label: String; let body: ChatRequestBody; var expectedSubstring: String? = nil
        var testDescription: String {
            label
        }
    }

    static let nonStreamingCases: [Case] = [
        .init(label: "text message", body: ChatRequestBody(messages: [.user(content: .text("Say 'Hello, World!' in one sentence."))]), expectedSubstring: "hello"),
        .init(label: "system message", body: ChatRequestBody(messages: [.system(content: .text("You are a helpful assistant that always responds in uppercase.")), .user(content: .text("Say hello"))])),
        .init(label: "multiple messages", body: ChatRequestBody(messages: [.user(content: .text("My name is Alice.")), .assistant(content: .text("Hello Alice! Nice to meet you.")), .user(content: .text("What's my name?"))]), expectedSubstring: "alice"),
        .init(label: "temperature", body: ChatRequestBody(messages: [.user(content: .text("Say 'test'"))], temperature: 0.5)),
        .init(label: "max tokens", body: ChatRequestBody(messages: [.user(content: .text("List the numbers 1 through 10."))], maxCompletionTokens: 512)), // reasoning content counts too
    ]

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured), arguments: nonStreamingCases)
    func `Non-streaming chat completion`(_ testCase: Case) async throws {
        let content = try await openRouterText(testCase.body, streaming: false)
        #expect(!content.isEmpty, "Response content was empty for \(testCase.label)")
        if let expected = testCase.expectedSubstring {
            #expect(content.lowercased().contains(expected))
        }
    }

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
    func `Streaming chat completion with text message`() async throws {
        let chunks = try await openRouterStream(ChatRequestBody(messages: [.user(content: .text("Count from 1 to 5, one number per line."))]))
        let fullContent = chunks.compactMap(\.textValue).joined()
        #expect(!chunks.isEmpty && !fullContent.isEmpty)
        #expect(fullContent.contains("1") || fullContent.contains("2") || fullContent.contains("3"))
    }

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
    func `Streaming chat completion collects all chunks`() async throws {
        let chunks = try await openRouterStream(ChatRequestBody(messages: [.user(content: .text("Write a short poem about testing."))]))
        #expect(!chunks.compactMap(\.textValue).isEmpty || !chunks.compactMap(\.reasoningValue).isEmpty)
    }
}

struct RemoteCompletionsChatToolTests {
    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
    func `Non-streaming chat completion with tool calls`() async throws {
        let response = try await TestHelpers.makeOpenRouterClient().chat(body: ChatRequestBody(messages: [.user(content: .text("What's the weather like in San Francisco?"))], tools: [TestHelpers.weatherTool]))
        if let tool = response.tools.first {
            #expect(tool.name == "get_weather")
        } else {
            #expect(!response.text.isEmpty)
        }
    }

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
    func `Streaming chat completion with tool calls`() async throws {
        let chunks = try await openRouterStream(ChatRequestBody(messages: [.user(content: .text("What's the weather in New York?"))], tools: [TestHelpers.weatherTool]))
        #expect(!chunks.compactMap(\.toolValue).isEmpty || !chunks.compactMap(\.textValue).isEmpty)
    }

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
    func `Streaming chat completion collects tool calls`() async throws {
        let chunks = try await openRouterStream(ChatRequestBody(messages: [.user(content: .text("Get weather for London"))], tools: [TestHelpers.weatherTool]))
        if let first = chunks.compactMap(\.toolValue).first {
            #expect(first.name == "get_weather")
        }
    }
}

struct RemoteCompletionsChatClientImageTests {
    enum InputKind: Sendable { case single, multiple, highDetail, conversation }
    struct InputCase: Sendable, CustomTestStringConvertible {
        let label, prompt: String; let kind: InputKind; let streaming: Bool; var expectedSubstring: String? = nil
        var testDescription: String {
            label
        }
    }

    static let inputCases: [InputCase] = [
        .init(label: "non-streaming image input", prompt: "What color is this image?", kind: .single, streaming: false, expectedSubstring: "red"),
        .init(label: "streaming image input", prompt: "Describe this image in one sentence.", kind: .single, streaming: true),
        .init(label: "image and text", prompt: "What is the primary color in this image? Answer in one word.", kind: .single, streaming: false),
        .init(label: "multiple images", prompt: "How many images did I send?", kind: .multiple, streaming: false),
        .init(label: "image detail high", prompt: "Describe this image.", kind: .highDetail, streaming: false),
        .init(label: "streaming image in conversation", prompt: "What color is this?", kind: .conversation, streaming: true),
    ]

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured), arguments: inputCases)
    func `Chat completion with image input`(_ testCase: InputCase) async throws {
        let imageURL = TestHelpers.createTestImageDataURL()
        let messages: [ChatRequestBody.Message] = switch testCase.kind {
        case .single: [.user(content: .parts([.text(testCase.prompt), .imageURL(imageURL)]))]
        case .multiple: [.user(content: .parts([.text(testCase.prompt), .imageURL(imageURL), .imageURL(TestHelpers.createTestImageDataURL(width: 200, height: 200))]))]
        case .highDetail: [.user(content: .parts([.text(testCase.prompt), .imageURL(imageURL, detail: .high)]))]
        case .conversation: [.user(content: .parts([.text(testCase.prompt), .imageURL(imageURL)])), .assistant(content: .text("The image is red.")), .user(content: .text("What about the shape?"))]
        }
        let content = try await openRouterText(ChatRequestBody(messages: messages), streaming: testCase.streaming)
        #expect(!content.isEmpty)
        if let expected = testCase.expectedSubstring {
            #expect(content.lowercased().contains(expected))
        }
    }

    @Test
    func `Image generation did decode image payload`() throws {
        let json = #"{"id":"gen-1765022540-E8rFudi6QOQq2QjD1dJ7","provider":"Google AI Studio","model":"moonshotai/kimi-k2.5","object":"chat.completion.chunk","created":1765022540,"choices":[{"index":0,"delta":{"role":"assistant","content":"","images":[{"type":"image_url","image_url":{"url":"data:image/png;base64,+DxxxxxJRU5ErkJggg=="},"index":0}]},"logprobs":null}]}"#
        let chunk = try JSONDecoder().decode(ChatCompletionChunk.self, from: Data(json.utf8))
        #expect(chunk.choices.first?.delta.images?.first?.imageURL != nil, "Expected to decode image data from image generation payload")
    }

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured))
    func `Image generation returns image payload`() async throws {
        let client = TestHelpers.makeOpenRouterClient()
        let request = ChatRequestBody(messages: [
            .system(content: .text("You are a professional icon designer. You must generate an image each time.")),
            .user(content: .text("Generate a black-and-white line-art cat icon. Keep it simple with clear outlines.")),
        ], maxCompletionTokens: nil, stream: false, temperature: 0.4)
        let imageData = try await client.chat(body: request).images.first?.data
        #expect(imageData != nil, "Expected image payload from moonshotai/kimi-k2.5")
        if imageData == nil {
            logger.error("imageGenerationProducesImage: missing image payload, model: \(client.model), baseURL: \(client.baseURL ?? "nil")")
        }
    }
}

struct RemoteCompletionsChatClientAudioTests {
    enum InputKind: Sendable { case single, conversation, audioAndImage }
    struct AudioCase: Sendable, CustomTestStringConvertible {
        let label, prompt: String; let kind: InputKind; let streaming: Bool
        var testDescription: String {
            label
        }
    }

    static let cases: [AudioCase] = [
        .init(label: "non-streaming audio input", prompt: "What is in this audio?", kind: .single, streaming: false),
        .init(label: "streaming audio input", prompt: "Transcribe this audio.", kind: .single, streaming: true),
        .init(label: "audio and text", prompt: "What language is spoken in this audio?", kind: .single, streaming: false),
        .init(label: "audio in conversation", prompt: "Listen to this audio.", kind: .conversation, streaming: false),
        .init(label: "streaming audio and image", prompt: "I'm sending you both an audio and an image. Describe what you see and hear.", kind: .audioAndImage, streaming: true),
    ]

    @Test(.enabled(if: TestHelpers.isOpenRouterAPIKeyConfigured), arguments: cases)
    func `Chat completion with audio input`(_ testCase: AudioCase) async throws {
        let audio = TestHelpers.createTestAudioBase64(format: "wav")
        let messages: [ChatRequestBody.Message] = switch testCase.kind {
        case .single: [.user(content: .parts([.text(testCase.prompt), .audioBase64(audio, format: "wav")]))]
        case .conversation: [.user(content: .parts([.text(testCase.prompt), .audioBase64(audio, format: "wav")])), .assistant(content: .text("I've processed the audio.")), .user(content: .text("What did you hear?"))]
        case .audioAndImage: [.user(content: .parts([.text(testCase.prompt), .audioBase64(audio, format: "wav"), .imageURL(TestHelpers.createTestImageDataURL())]))]
        }
        let content = try await openRouterText(ChatRequestBody(messages: messages), streaming: testCase.streaming)
        #expect(!content.isEmpty)
    }
}

/// Runs the real streaming client against a local OpenAI-compatible server (oMLX, `mlx_lm.server`,
/// llama.cpp, LM Studio, ...). Enabled only when `CHATCLIENTKIT_LOCAL_SERVER_URL` and
/// `CHATCLIENTKIT_LOCAL_SERVER_MODEL` are set.
struct LocalServerToolCallTests {
    static let baseURL = ProcessInfo.processInfo.environment["CHATCLIENTKIT_LOCAL_SERVER_URL"] ?? ""
    static let model = ProcessInfo.processInfo.environment["CHATCLIENTKIT_LOCAL_SERVER_MODEL"] ?? ""
    static let isConfigured = !baseURL.isEmpty && !model.isEmpty

    static let weatherTool: ChatRequestBody.Tool = .function(
        name: "get_weather", description: "Get the current weather for a city",
        parameters: ["type": "object", "properties": ["city": ["type": "string", "description": "City name"]], "required": ["city"]], strict: nil
    )
    static let searchTool: ChatRequestBody.Tool = .function(
        name: "web_search", description: "Search the web",
        parameters: ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"]], strict: nil
    )

    @Test(.enabled(if: isConfigured))
    func `Streamed tool call from a local server comes out whole`() async throws {
        // A small model sometimes answers in text instead; ask again.
        let calls = try await firstCalls(prompt: "What is the weather in Tokyo right now? Call get_weather.", tools: [Self.weatherTool, Self.searchTool])
        #expect(calls.count == 1)
        let call = try #require(calls.first)
        #expect(call.name == "get_weather")
        let arguments = try #require(Self.jsonObject(call.args))
        #expect((arguments["city"] as? String)?.isEmpty == false)
    }

    @Test(.enabled(if: isConfigured))
    func `Every streamed call from a local server parses`() async throws {
        let calls = try await firstCalls(prompt: "Get the weather in Tokyo and the weather in Paris. Call get_weather once per city.", tools: [Self.weatherTool])
        #expect(!calls.isEmpty)
        for call in calls {
            #expect(call.name == "get_weather")
            #expect(Self.jsonObject(call.args) != nil, "arguments do not parse: \(call.args)")
        }
        #expect(Set(calls.map(\.id)).count == calls.count)
    }

    private func firstCalls(prompt: String, tools: [ChatRequestBody.Tool]) async throws -> [ToolRequest] {
        for _ in 1 ... 4 {
            let calls = try await streamCalls(prompt: prompt, tools: tools)
            if !calls.isEmpty {
                return calls
            }
        }
        return []
    }

    private func streamCalls(prompt: String, tools: [ChatRequestBody.Tool]) async throws -> [ToolRequest] {
        let client = RemoteCompletionsChatClient(model: Self.model, baseURL: Self.baseURL, path: "/v1/chat/completions", apiKey: "sk-local")
        let body = ChatRequestBody(messages: [.system(content: .text("You are a helpful assistant. Use the provided tools when they help.")), .user(content: .text(prompt))], tools: tools)
        let calls = try await TestHelpers.collectChunks(from: client.streamingChat(body: body)).compactMap(\.toolValue)
        for call in calls {
            print("[LocalServerToolCallTests] tool call id=\(call.id) name=\(call.name) args=\(call.args)")
        }
        let errors = client.collectedErrors ?? ""
        #expect(errors.isEmpty, "collected errors: \(errors)")
        print("[LocalServerToolCallTests] \(calls.count) call(s)")
        return calls
    }

    static func jsonObject(_ text: String) -> [String: Any]? {
        text.data(using: .utf8).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
}
