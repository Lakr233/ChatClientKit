import Foundation

public struct RemoteCompletionsChatErrorExtractor: Sendable {
    public let unknownErrorMessage: String

    public init(unknownErrorMessage: String = String(localized: "Unknown Error")) {
        self.unknownErrorMessage = unknownErrorMessage
    }

    public func extractError(from input: Data) -> Swift.Error? {
        guard let dictionary = try? JSONSerialization.jsonObject(with: input) as? [String: Any] else { return nil }

        if let status = dictionary["status"] as? Int, (400 ... 599).contains(status) {
            let domain = dictionary["error"] as? String ?? unknownErrorMessage
            let message = extractMessage(in: dictionary) ?? "Server returns an error: \(status) \(domain)"
            return NSError(domain: domain, code: status, userInfo: [NSLocalizedDescriptionKey: message])
        }

        if let status = dictionary["status"] as? String {
            let successStatus: Set = ["succeeded", "completed", "success", "incomplete", "in_progress", "queued"]
            if !successStatus.contains(status.lowercased()) {
                let message = extractMessage(in: dictionary) ?? "Server returns an error status: \(status)"
                return NSError(domain: String(localized: "Server Error"), code: 0, userInfo: [NSLocalizedDescriptionKey: message])
            }
        }

        if let errorContent = dictionary["error"] as? [String: Any], !errorContent.isEmpty {
            let message = errorContent["message"] as? String ?? unknownErrorMessage
            let code = errorContent["code"] as? Int ?? 403
            let details: String = if let metadata = errorContent["metadata"],
                                     let data = try? JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys]),
                                     let detail = String(data: data, encoding: .utf8)
            {
                detail
            } else {
                ""
            }
            let full = ["\(message) @ \(code)", details].filter { !$0.isEmpty }.joined(separator: "\n")
            return NSError(domain: String(localized: "Server Error"), code: code, userInfo: [NSLocalizedDescriptionKey: full])
        }
        return nil
    }

    public func extractMessage(in dictionary: [String: Any]) -> String? {
        var queue: [Any] = [dictionary]
        while !queue.isEmpty {
            guard let dict = queue.removeFirst() as? [String: Any] else { continue }
            if let message = dict["message"] as? String {
                return message
            }
            queue.append(contentsOf: dict.values)
        }
        return nil
    }
}
