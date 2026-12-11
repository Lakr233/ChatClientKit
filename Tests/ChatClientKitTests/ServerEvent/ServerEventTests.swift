@testable import ChatClientKit
import Foundation
import Testing

struct ServerEventTests {
    struct ParseCase: Sendable {
        let raw: String
        var mode: EventSource.Mode = .default
        var id: String? = nil, event: String? = nil, data: String? = nil, time: String? = nil
        var other: [String: String]? = nil
        var expectsNil: Bool = false
    }

    static let parseCases: [ParseCase] = [
        .init(raw: "id: 42\nevent: delta\ntime: 100\ndata:  hello\ndata: world:1\n", id: "42", event: "delta", data: " hello\nworld:1", time: "100"),
        .init(raw: ": comment\ndata:\nunknown: ignored\n", expectsNil: true),
        .init(raw: "heartbeat", other: ["heartbeat": ""]),
        .init(raw: "data: line1\nline2", mode: .dataOnly, data: "line1\nline2"),
    ]

    @Test(arguments: parseCases)
    func `ServerSentEvent.parse handles fields, comments, modes, and empty frames`(_ testCase: ParseCase) {
        let parsed = ServerSentEvent.parse(from: Data(testCase.raw.utf8), mode: testCase.mode)
        if testCase.expectsNil {
            #expect(parsed == nil); return
        }
        #expect(parsed?.id == testCase.id)
        #expect(parsed?.event == testCase.event)
        #expect(parsed?.data == testCase.data)
        #expect(parsed?.time == testCase.time)
        #expect(parsed?.other == testCase.other)
    }

    @Test
    func `EVEvent.isEmpty reflects whether any field carries a non-empty value`() {
        #expect(ServerSentEvent().isEmpty)
        #expect(ServerSentEvent(id: "", event: "", data: "", other: [:], time: "").isEmpty)
        let nonEmpty = [ServerSentEvent(id: "1"), ServerSentEvent(event: "ping"), ServerSentEvent(data: "x"), ServerSentEvent(other: ["k": ""]), ServerSentEvent(time: "5")]
        #expect(nonEmpty.allSatisfy { !$0.isEmpty })
    }

    @Test(arguments: ["\n\n", "\r\n\r\n"])
    func `ServerEventParser frames incremental LF and CRLF chunks and drops comments`(_ delimiter: String) {
        let lineBreak = delimiter == "\r\n\r\n" ? "\r\n" : "\n"
        var parser = ServerEventParser()
        #expect(parser.parse(Data("id: 1\(lineBreak)data: hel".utf8)).isEmpty)
        let firstBatch = parser.parse(Data("lo\(delimiter): keepalive\(delimiter)data: sec".utf8))
        #expect(firstBatch.map { $0.id } == ["1"])
        #expect(firstBatch.map { $0.data } == ["hello"])
        #expect(parser.parse(Data("ond\(delimiter)".utf8)).map { $0.data } == ["second"])
    }

    @Test
    func `EventSource.DataTask enforces single consumption, cancel state, and status errors`() async throws {
        let task = try EventSource(timeoutInterval: 5).dataTask(for: URLRequest(url: #require(URL(string: "invalid://sse-test"))))
        #expect(task.readyState == .none && task.lastMessageId.isEmpty)

        let first = task.events()
        var duplicate: [EventSource.EventType] = []
        for await event in task.events() {
            duplicate.append(event)
        }
        if case let .error(error as EventSourceError) = duplicate.first, case .alreadyConsumed = error, duplicate.count == 1 {
            #expect(error.errorDescription != nil)
        } else {
            Issue.record("Expected single EventSourceError.alreadyConsumed on second events() call")
        }
        for await _ in first {}
        #expect(task.readyState == .closed)

        let cancelTask = try EventSource().dataTask(for: URLRequest(url: #require(URL(string: "invalid://sse-cancel"))))
        cancelTask.lastMessageId = "evt-9"
        cancelTask.cancel(urlSession: URLSession(configuration: .ephemeral))
        #expect(cancelTask.readyState == .closed && cancelTask.lastMessageId.isEmpty)

        let collector = ErrorCollector.new(), extractor = RemoteCompletionsChatErrorExtractor()
        await collectRemoteError(EventSourceError.connectionError(statusCode: 503, response: Data(#"{"error":{"message":"overloaded","code":503}}"#.utf8)), into: collector, extractor: extractor)
        #expect(await collector.getError() == "overloaded @ 503")
        await collectRemoteError(EventSourceError.connectionError(statusCode: 502, response: Data()), into: collector, extractor: extractor)
        #expect(await collector.getError()?.contains("502") == true)
    }
}
