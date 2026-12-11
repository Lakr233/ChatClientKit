internal import OSLog
import Foundation

let logger = Logger(subsystem: "ChatClientKit", category: "ChatClientKit")

extension MainActor {
    static func isolated<T: Sendable>(_ body: @MainActor @Sendable () throws -> T) rethrows -> T {
        Thread.isMainThread ? try MainActor.assumeIsolated { try body() } : try DispatchQueue.main.sync { try body() }
    }
}

extension JSONEncoder {
    /// Deterministic JSON encoding (sorted keys) so tool schemas and request fields remain
    /// byte-stable across turns for remote inference prefix caching (e.g. llama.cpp).
    static var stableRequestEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

extension String {
    func trimmingCharactersFromStart(in set: CharacterSet) -> String {
        let index = firstIndex { !$0.isSingleScalar(in: set) } ?? endIndex
        return index == startIndex ? self : String(self[index...])
    }

    func trimmingCharactersFromEnd(in set: CharacterSet) -> String {
        guard let last = lastIndex(where: { !$0.isSingleScalar(in: set) }) else { return "" }
        let end = index(after: last)
        return end == endIndex ? self : String(self[..<end])
    }
}

private extension Character {
    func isSingleScalar(in set: CharacterSet) -> Bool {
        unicodeScalars.count == 1 && set.contains(unicodeScalars.first!)
    }
}
