// Copyright © 2023 Firdavs Khaydarov (Recouse). MIT License.

internal import os
import Foundation

public enum EventSourceError: LocalizedError {
    case undefinedConnectionError
    case connectionError(statusCode: Int, response: Data)
    case alreadyConsumed

    public var errorDescription: String? {
        if case .alreadyConsumed = self {
            "The `DataTask` events stream is already being consumed by another task."
        } else {
            nil
        }
    }
}

public struct EventSource: Sendable {
    public enum Mode: Sendable { case `default`, dataOnly }
    public enum ReadyState: Int, Sendable { case none = -1, connecting = 0, open = 1, closed = 2 }
    public enum EventType: Sendable { case error(Error), event(EVEvent), open, closed }

    private let eventParser: @Sendable () -> EventParser
    public var timeoutInterval: TimeInterval

    public init(mode: Mode = .default, timeoutInterval: TimeInterval = 300) {
        self.init(mode: mode, eventParser: ServerEventParser(mode: mode), timeoutInterval: timeoutInterval)
    }

    public init(mode _: Mode = .default, eventParser: @autoclosure @escaping @Sendable () -> EventParser, timeoutInterval: TimeInterval = 300) {
        self.eventParser = eventParser
        self.timeoutInterval = timeoutInterval
    }

    public func dataTask(for urlRequest: URLRequest) -> DataTask {
        DataTask(urlRequest: urlRequest, eventParser: eventParser(), timeoutInterval: timeoutInterval)
    }
}

public extension EventSource {
    class DataTask: @unchecked Sendable {
        private struct State: Sendable {
            var readyState: ReadyState = .none
            var lastMessageId = ""
            var consumed = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let eventParser: EventParser
        private let timeoutInterval: TimeInterval

        public let urlRequest: URLRequest

        public var readyState: ReadyState {
            get { state.withLock { $0.readyState } }
            set { state.withLock { $0.readyState = newValue } }
        }

        public var lastMessageId: String {
            get { state.withLock { $0.lastMessageId } }
            set { state.withLock { $0.lastMessageId = newValue } }
        }

        init(urlRequest: URLRequest, eventParser: EventParser, timeoutInterval: TimeInterval) {
            self.urlRequest = urlRequest
            self.eventParser = eventParser
            self.timeoutInterval = timeoutInterval
        }

        public func events() -> AsyncStream<EventType> {
            let lastEventID: String? = state.withLock { state in
                guard !state.consumed else { return nil }
                state.consumed = true
                state.readyState = .connecting
                return state.lastMessageId
            }

            guard let lastEventID else {
                return AsyncStream { continuation in
                    continuation.yield(.error(EventSourceError.alreadyConsumed))
                    continuation.finish()
                }
            }

            return AsyncStream { continuation in
                let configuration = URLSessionConfiguration.default
                configuration.httpAdditionalHeaders = ["Accept": "text/event-stream", "Cache-Control": "no-store", "Last-Event-ID": lastEventID]
                configuration.timeoutIntervalForRequest = timeoutInterval
                configuration.timeoutIntervalForResource = timeoutInterval

                let delegate = SessionDelegate(dataTask: self, parser: eventParser, continuation: continuation)
                let urlSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                continuation.onTermination = { @Sendable _ in self.cancel(urlSession: urlSession) }
                urlSession.dataTask(with: urlRequest).resume()
            }
        }

        public func cancel(urlSession: URLSession) {
            state.withLock {
                $0.readyState = .closed
                $0.lastMessageId = ""
            }
            urlSession.invalidateAndCancel()
        }

        fileprivate func markOpenIfNeeded() -> Bool {
            state.withLock { state in
                guard state.readyState != .open, state.readyState != .closed else { return false }
                state.readyState = .open
                return true
            }
        }

        fileprivate func close(with error: Error? = nil, stream continuation: AsyncStream<EventType>.Continuation, urlSession: URLSession) {
            let shouldFinish = state.withLock { state in
                let wasOpen = state.readyState != .closed
                state.readyState = .closed
                state.lastMessageId = ""
                return wasOpen
            }
            if shouldFinish {
                if let error {
                    continuation.yield(.error(error))
                }
                continuation.yield(.closed)
                continuation.finish()
            }
            urlSession.invalidateAndCancel()
        }
    }
}

/// URLSession serializes delegate callbacks on its internal queue (`delegateQueue: nil`),
/// so mutable `parser` and `errorStatusCode` need no separate locking.
private final class SessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Strongly retains `dataTask` so iterating `task.events()` without holding `task` survives `-O`.
    private let dataTask: EventSource.DataTask
    private let continuation: AsyncStream<EventSource.EventType>.Continuation
    private var parser: EventParser
    private var errorStatusCode: Int?

    init(dataTask: EventSource.DataTask, parser: EventParser, continuation: AsyncStream<EventSource.EventType>.Continuation) {
        self.dataTask = dataTask
        self.parser = parser
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
        dataTask.close(with: error, stream: continuation, urlSession: session)
    }

    func urlSession(_ session: URLSession, dataTask _: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard dataTask.readyState != .closed, let httpResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        if httpResponse.statusCode == 204 {
            // Cancel the HTTP task before closing the stream to preserve callback ordering.
            completionHandler(.cancel)
            dataTask.close(stream: continuation, urlSession: session)
            return
        }

        if (200 ... 299).contains(httpResponse.statusCode) {
            if dataTask.markOpenIfNeeded() {
                continuation.yield(.open)
            }
        } else {
            // Defer error emission until body data arrives (empty body closes cleanly at EOF).
            errorStatusCode = httpResponse.statusCode
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask _: URLSessionDataTask, didReceive data: Data) {
        guard dataTask.readyState != .closed else { return }

        if let statusCode = errorStatusCode {
            errorStatusCode = nil
            dataTask.close(with: EventSourceError.connectionError(statusCode: statusCode, response: data), stream: continuation, urlSession: session)
            return
        }

        let events = parser.parse(data)
        if let lastID = events.last(where: { $0.id != nil })?.id {
            dataTask.lastMessageId = lastID
        }
        for event in events {
            continuation.yield(.event(event))
        }
    }
}
