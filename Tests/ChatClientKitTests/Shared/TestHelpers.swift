@testable import ChatClientKit
import CoreFoundation
import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import MLX
import os
import Testing

enum TestHelpers {
    // MARK: - Test Conditions & Shared Constants

    static var isOpenRouterAPIKeyConfigured: Bool {
        loadAPIKey(named: "OPENROUTER_API_KEY") != nil
    }

    static var isMLXModelAvailable: Bool {
        guard #available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *) else { return false }
        return !MLX.GPU.deviceInfo().architecture.isEmpty && fixtureURL(named: "mlx_testing_model") != nil
    }

    static var isAppleIntelligenceAvailable: Bool {
        if #available(iOS 26, macOS 26, macCatalyst 26, *) {
            AppleIntelligenceModel.shared.isAvailable
        } else {
            false
        }
    }

    static var isOpenRouterResponsesFixtureConfigured: Bool {
        loadResponsesFixture(named: openRouterFixtureName) != nil
    }

    static var isFireworksResponsesFixtureConfigured: Bool {
        loadResponsesFixture(named: fireworksFixtureName) != nil
    }

    static let defaultOpenRouterModel = "moonshotai/kimi-k2.5"
    static let weatherTool: ChatRequestBody.Tool = .function(
        name: "get_weather", description: "Get the current weather in a given location",
        parameters: [
            "type": "object", "required": ["location"],
            "properties": ["location": ["type": "string", "description": "The city and state, e.g. San Francisco, CA"], "unit": ["type": "string", "enum": ["celsius", "fahrenheit"]]],
        ],
        strict: nil
    )

    private static let openRouterHeaders = ["HTTP-Referer": "https://flowdown.ai/", "X-Title": "FlowDown"]
    private static let openRouterFixtureName = "Export-kimi-k2.5@openrouter.ai@moonshotai.fdmodel"
    private static let fireworksFixtureName = "Export-fireworks_routers_kimi-k2p5-turbo@api.fireworks.ai@accounts.fdmodel"
    private static let minimalWAVHeader: [UInt8] = [
        0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,
        0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x80, 0x3E, 0x00, 0x00, 0x00, 0x7D, 0x00, 0x00,
        0x02, 0x00, 0x10, 0x00, 0x64, 0x61, 0x74, 0x61, 0x00, 0x00, 0x00, 0x00,
    ]

    // MARK: - Live Clients, Fixtures & Media

    static func requireAPIKey(_ name: String = "OPENROUTER_API_KEY") -> String {
        loadAPIKey(named: name) ?? "sk-is-missing"
    }

    static func loadAPIKey(named name: String) -> String? {
        if let value = ProcessInfo.processInfo.environment[name], !value.isEmpty {
            return value
        }
        let content = (try? String(contentsOf: testingDirectory.appendingPathComponent("openrouter.sk"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (content?.isEmpty ?? true) ? nil : content
    }

    static func makeOpenRouterClient() -> RemoteCompletionsChatClient {
        RemoteCompletionsChatClient(model: defaultOpenRouterModel, baseURL: "https://openrouter.ai/api", path: "/v1/chat/completions", apiKey: requireAPIKey(), additionalHeaders: openRouterHeaders)
    }

    static func makeOpenRouterResponsesClient(model: String = defaultOpenRouterModel) -> RemoteResponsesChatClient {
        RemoteResponsesChatClient(model: model, baseURL: "https://openrouter.ai/api", path: "/v1/responses", apiKey: requireAPIKey(), additionalHeaders: openRouterHeaders)
    }

    static func makeOpenRouterFixtureResponsesClient() -> RemoteResponsesChatClient {
        requireResponsesFixture(named: openRouterFixtureName)
    }

    static func makeFireworksFixtureResponsesClient() -> RemoteResponsesChatClient {
        requireResponsesFixture(named: fireworksFixtureName)
    }

    static func fixtureURLOrSkip(named name: String, file: StaticString = #filePath) -> URL {
        guard let url = fixtureURL(named: name, file: file) else {
            fatalError("Fixture \(name) not found. Expected at ~/.testing/\(name) or <repo>/.test/\(name).")
        }
        return url
    }

    static func fixtureURL(named name: String, file: StaticString = #filePath) -> URL? {
        let homeFixture = testingDirectory.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: homeFixture.path) {
            return homeFixture
        }
        return findInAncestors(".test/\(name)", isDirectory: true, from: file)
    }

    static func createTestImageDataURL(width: Int = 100, height: Int = 100) -> URL {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { fatalError("Failed to create CGContext") }
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let image = context.makeImage(), let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil)
        else { fatalError("Failed to create image destination") }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { fatalError("Failed to finalize image destination") }
        return URL(string: "data:image/png;base64,\((data as Data).base64EncodedString())")!
    }

    static func createTestAudioBase64(format _: String = "wav") -> String {
        Data(minimalWAVHeader).base64EncodedString()
    }

    // MARK: - Mock Clients, Streams & JSON

    static func makeMockDependencies(
        events: [EventSource.EventType] = [], eventSourceFactory: EventSourceProducing? = nil,
        sessionHandler: (@Sendable (URLRequest) throws -> (Data, URLResponse))? = nil,
        requestSanitizer: RequestSanitizing = RequestSanitizer()
    ) -> RemoteClientDependencies {
        var dependencies = RemoteClientDependencies.live
        dependencies.session = sessionHandler.map { MockURLSession(handler: $0) } ?? MockURLSession()
        dependencies.eventSourceFactory = eventSourceFactory ?? MockEventSourceFactory(events)
        dependencies.requestSanitizer = requestSanitizer
        return dependencies
    }

    static func makeMockCompletionsClient(
        model: String = "gpt-test", baseURL: String? = "https://example.com", path: String? = "/v1/chat/completions",
        apiKey: String? = "test-key", events: [EventSource.EventType] = [],
        sessionHandler: (@Sendable (URLRequest) throws -> (Data, URLResponse))? = nil,
        additionalHeaders: [String: String] = [:], additionalBodyField: [String: Any] = [:],
        requestSanitizer: RequestSanitizing = RequestSanitizer()
    ) -> RemoteCompletionsChatClient {
        RemoteCompletionsChatClient(
            model: model, baseURL: baseURL, path: path, apiKey: apiKey,
            additionalHeaders: additionalHeaders, additionalBodyField: additionalBodyField,
            dependencies: makeMockDependencies(events: events, sessionHandler: sessionHandler, requestSanitizer: requestSanitizer)
        )
    }

    static func makeMockResponsesClient(
        model: String = "gpt-resp", baseURL: String? = "https://example.com", path: String? = "/v1/responses",
        apiKey: String? = "test-key", events: [EventSource.EventType] = [],
        sessionHandler: (@Sendable (URLRequest) throws -> (Data, URLResponse))? = nil,
        additionalHeaders: [String: String] = [:], additionalBodyField: [String: Any] = [:],
        requestSanitizer: RequestSanitizing = RequestSanitizer()
    ) -> RemoteResponsesChatClient {
        RemoteResponsesChatClient(
            model: model, baseURL: baseURL, path: path, apiKey: apiKey,
            additionalHeaders: additionalHeaders, additionalBodyField: additionalBodyField,
            dependencies: makeMockDependencies(events: events, sessionHandler: sessionHandler, requestSanitizer: requestSanitizer)
        )
    }

    static func sseEvents(from payloads: [String], includeDone: Bool = false) -> [EventSource.EventType] {
        [.open] + (includeDone ? payloads + ["[DONE]"] : payloads).map { EventSource.EventType.event(ServerSentEvent(data: $0)) } + [.closed]
    }

    static func streamCompletionsChunks(
        payloads: [String], body: ChatRequestBody = ChatRequestBody(messages: [.user(content: .text("Hi"))]),
        model: String = "gpt-test", includeDone: Bool = true, onToolDelta: (@Sendable (ToolRequest) -> Void)? = nil
    ) async throws -> [ChatResponseChunk] {
        let client = makeMockCompletionsClient(model: model, events: sseEvents(from: payloads, includeDone: includeDone))
        let chunks = try await collectChunks(from: client.streamingChat(body: body, onToolDelta: onToolDelta))
        #expect(client.collectedErrors == nil)
        return chunks
    }

    static func streamResponsesChunks(
        payloads: [String], body: ChatRequestBody = ChatRequestBody(messages: [.user(content: .text("Hi"))]),
        model: String = "gpt-resp", onToolDelta: (@Sendable (ToolRequest) -> Void)? = nil
    ) async throws -> [ChatResponseChunk] {
        let client = makeMockResponsesClient(model: model, events: sseEvents(from: payloads))
        let chunks = try await collectChunks(from: client.streamingChat(body: body, onToolDelta: onToolDelta))
        #expect(client.collectedErrors == nil)
        return chunks
    }

    static func collectChunks<S: AsyncSequence>(from stream: S) async throws -> [ChatResponseChunk] where S.Element == ChatResponseChunk {
        var chunks: [ChatResponseChunk] = []
        for try await chunk in stream {
            chunks.append(chunk)
        }
        return chunks
    }

    static func jsonObject(from data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func jsonObject(from request: URLRequest) throws -> [String: Any] {
        try jsonObject(from: #require(request.httpBody))
    }

    // MARK: - Private Helpers

    private static var testingDirectory: URL {
        #if os(macOS)
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".testing")
        #else
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent(".testing")
        #endif
    }

    private static func findInAncestors(_ relativePath: String, isDirectory: Bool = false, from file: StaticString = #filePath) -> URL? {
        var dir = URL(fileURLWithPath: "\(file)").deletingLastPathComponent()
        while true {
            let candidate = dir.appendingPathComponent(relativePath, isDirectory: isDirectory)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            let parent = dir.deletingLastPathComponent()
            if parent == dir {
                return nil
            }
            dir = parent
        }
    }

    private static func requireResponsesFixture(named name: String) -> RemoteResponsesChatClient {
        guard let client = loadResponsesFixture(named: name) else { fatalError("Fixture \(name) not found or invalid.") }
        return client
    }

    private static func loadResponsesFixture(named name: String) -> RemoteResponsesChatClient? {
        guard let url = findInAncestors(name), let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let endpoint = plist["endpoint"] as? String, let model = plist["model_identifier"] as? String,
              let apiKey = plist["token"] as? String, let resolved = resolveEndpointComponents(from: endpoint)
        else { return nil }
        let bodyText = (plist["bodyFields"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bodyFields = bodyText.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return RemoteResponsesChatClient(model: model, baseURL: resolved.baseURL, path: resolved.path, apiKey: apiKey, additionalHeaders: plist["headers"] as? [String: String] ?? [:], additionalBodyField: bodyFields)
    }

    private static func resolveEndpointComponents(from endpoint: String) -> (baseURL: String, path: String)? {
        guard !endpoint.isEmpty else { return nil }
        guard let components = URLComponents(string: endpoint), components.host != nil else { return (endpoint, "/") }
        var base = URLComponents()
        (base.scheme, base.user, base.password, base.host, base.port) = (components.scheme, components.user, components.password, components.host, components.port)
        guard let baseURL = base.string else { return nil }
        var path = URLComponents()
        (path.path, path.queryItems, path.fragment) = (components.path.isEmpty ? "/" : components.path, components.queryItems, components.fragment)
        return (baseURL, path.string ?? path.path)
    }
}

// MARK: - Shared Test Doubles

struct StubTestError: LocalizedError {
    let message: String
    init(_ message: String = "Stub test error") {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

final class MockURLSession: URLSessioning, Sendable {
    private let recordedRequest = OSAllocatedUnfairLock<URLRequest?>(initialState: nil)
    private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)
    var lastRequest: URLRequest? {
        recordedRequest.withLock { $0 }
    }

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse) = { _ in throw StubTestError() }) {
        self.handler = handler
    }

    convenience init(result: Result<(Data, URLResponse), Error>) {
        self.init { _ in try result.get() }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        recordedRequest.withLock { $0 = request }
        return try handler(request)
    }
}

final class MockEventSourceFactory: EventSourceProducing, EventStreamTask, Sendable {
    private let recordedRequest = OSAllocatedUnfairLock<URLRequest?>(initialState: nil)
    private let recordedEvents: [EventSource.EventType]
    private let handler: (@Sendable (URLRequest) -> [EventSource.EventType])?
    var lastRequest: URLRequest? {
        recordedRequest.withLock { $0 }
    }

    init(_ events: [EventSource.EventType] = []) {
        recordedEvents = events; handler = nil
    }

    init(_ handler: @escaping @Sendable (URLRequest) -> [EventSource.EventType]) {
        recordedEvents = []; self.handler = handler
    }

    func makeDataTask(for request: URLRequest) -> EventStreamTask {
        recordedRequest.withLock { $0 = request }
        return handler.map { MockEventSourceFactory($0(request)) } ?? self
    }

    func events() -> AsyncStream<EventSource.EventType> {
        let snapshot = recordedEvents
        return AsyncStream { continuation in
            for event in snapshot {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }
}

extension RemoteCompletionsChatClient {
    var mockEventFactory: MockEventSourceFactory? {
        dependencies.eventSourceFactory as? MockEventSourceFactory
    }

    var mockSession: MockURLSession? {
        dependencies.session as? MockURLSession
    }
}

extension RemoteResponsesChatClient {
    var mockEventFactory: MockEventSourceFactory? {
        dependencies.eventSourceFactory as? MockEventSourceFactory
    }

    var mockSession: MockURLSession? {
        dependencies.session as? MockURLSession
    }
}
