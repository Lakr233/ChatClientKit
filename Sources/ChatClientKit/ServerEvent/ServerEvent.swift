// Copyright © 2023 Firdavs Khaydarov (Recouse). MIT License.

import Foundation

public protocol EVEvent: Sendable {
    var id: String? { get }
    var event: String? { get }
    var data: String? { get }
    var other: [String: String]? { get }
    var time: String? { get }
}

public extension EVEvent {
    var isEmpty: Bool {
        (id?.isEmpty ?? true) && (event?.isEmpty ?? true) && (data?.isEmpty ?? true)
            && (other?.isEmpty ?? true) && (time?.isEmpty ?? true)
    }
}

public protocol EventParser: Sendable {
    mutating func parse(_ data: Data) -> [EVEvent]
}

public struct ServerSentEvent: EVEvent {
    public var id: String?
    public var event: String?
    public var data: String?
    public var other: [String: String]?
    public var time: String?

    public init(id: String? = nil, event: String? = nil, data: String? = nil, other: [String: String]? = nil, time: String? = nil) {
        self.id = id
        self.event = event
        self.data = data
        self.other = other
        self.time = time
    }

    public static func parse(from data: Data, mode: EventSource.Mode = .default) -> ServerSentEvent? {
        let rows = mode == .default ? data.split(separator: ServerEventParser.lf) : [data]
        var message = ServerSentEvent()

        for row in rows {
            if row.isEmpty || row.first == ServerEventParser.colon {
                continue
            }

            // Keep default `omittingEmptySubsequences: true` so bare `field:` yields `nil` rather than `""`.
            let keyValue = row.split(separator: ServerEventParser.colon, maxSplits: 1)
            let key = String(decoding: keyValue[0], as: UTF8.self)
            // Per SSE spec, strip at most one leading ASCII space from the field value.
            let rawValue = keyValue.count > 1 ? String(decoding: keyValue[1], as: UTF8.self) : nil
            let value = rawValue.map { $0.hasPrefix(" ") ? String($0.dropFirst()) : $0 }

            switch key {
            case "id": message.id = value
            case "event": message.event = value
            case "data": message.data = message.data.map { $0 + "\n" + (value ?? "") } ?? value
            case "time": message.time = value
            default:
                // Non-empty lines without a colon record the whole line as an `other` key with an empty value.
                if !row.contains(ServerEventParser.colon) {
                    if message.other == nil {
                        message.other = [key: ""]
                    } else {
                        message.other?[key] = ""
                    }
                }
            }
        }

        return message.isEmpty ? nil : message
    }
}

struct ServerEventParser: EventParser {
    fileprivate static let lf: UInt8 = 0x0A
    private static let cr: UInt8 = 0x0D
    fileprivate static let colon: UInt8 = 0x3A
    private static let separators: [[UInt8]] = [[lf, lf], [cr, lf, cr, lf]]

    let mode: EventSource.Mode
    private var buffer = Data()

    init(mode: EventSource.Mode = .default) {
        self.mode = mode
    }

    mutating func parse(_ data: Data) -> [EVEvent] {
        buffer.append(data)
        guard let (separator, lastRange) = Self.separators
            .compactMap({ sep in buffer.lastRange(of: sep).map { (sep, $0) } })
            .max(by: { $0.1.upperBound < $1.1.upperBound })
        else { return [] }

        let complete = buffer[..<lastRange.upperBound]
        buffer = Data(buffer[lastRange.upperBound...])
        return complete.split(separator: separator).compactMap { ServerSentEvent.parse(from: Self.clean($0), mode: mode) }
    }

    private static func clean(_ messageData: Data) -> Data {
        var cleanData = messageData
        while let last = cleanData.last, last == cr || last == lf {
            cleanData = cleanData.dropLast()
        }
        let cleanedLines = cleanData.split(separator: lf).map { line -> Data in
            var trimmed = line.drop(while: { $0 == cr })
            while trimmed.last == cr {
                trimmed = trimmed.dropLast()
            }
            return trimmed
        }
        return Data(cleanedLines.joined(separator: [lf]))
    }
}
