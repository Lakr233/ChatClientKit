internal import FoundationModels
import Foundation

@available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
enum AppleIntelligenceToolError: Error { case invocationCaptured(ToolRequest) }

@available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
struct AppleIntelligenceToolProxy: Tool {
    typealias Conversion = (tools: [any Tool], skipped: [(name: String, error: any Error)])
    let name, description: String
    let parameters: GenerationSchema

    init(name: String, description: String?, parameters: [String: AnyCodingValue]?) throws {
        (self.name, self.description) = (name, description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        self.parameters = try AppleIntelligenceToolSchema.makeGenerationSchema(from: parameters)
    }

    func call(arguments: GeneratedContent) async throws -> String {
        throw AppleIntelligenceToolError.invocationCaptured(ToolRequest(name: name, args: arguments.jsonString))
    }

    /// Converts each tool independently so one unreadable schema drops only that tool;
    /// throws only when every tool failed and `toolChoice` requires one.
    static func makeProxies(from tools: [ChatRequestBody.Tool], toolChoice: ChatRequestBody.ToolChoice?) throws -> Conversion {
        var proxies: [any Tool] = [], skipped: [(name: String, error: any Error)] = []
        for case let .function(name, description, parameters, _) in tools {
            do { try proxies.append(AppleIntelligenceToolProxy(name: name, description: description, parameters: parameters)) } catch {
                logger.warning("skipping tool \(name, privacy: .public) for Apple Intelligence: its parameter schema could not be converted: \(String(describing: error), privacy: .public)")
                skipped.append((name, error))
            }
        }
        if proxies.isEmpty, let first = skipped.first, toolChoice != nil, toolChoice != .auto {
            throw first.error
        }
        return (proxies, skipped)
    }
}

@available(iOS 26.0, macOS 26, macCatalyst 26.0, *)
enum AppleIntelligenceToolSchema {
    static func makeGenerationSchema(from parameters: [String: AnyCodingValue]?) throws -> GenerationSchema {
        let raw = parameters?.untypedDictionary ?? ["type": "object", "properties": [String: Any]()]
        let data = try JSONSerialization.data(withJSONObject: normalize(AppleIntelligenceJSONSchemaSanitizer.sanitize(raw), title: "ToolArguments"), options: [.sortedKeys])
        return try JSONDecoder().decode(GenerationSchema.self, from: data)
    }

    private static func normalize(_ value: Any, title: String) -> Any {
        if let array = value as? [Any] {
            return array.enumerated().map { normalize($1, title: "\(title)Item\($0)") }
        }
        guard var object = value as? [String: Any] else { return value }
        let properties = object["properties"] as? [String: Any]
        if object["type"] as? String == "object" || properties != nil {
            let names = properties?.keys.sorted() ?? []
            object["type"] = "object"
            object["title"] = object["title"] ?? title
            object["properties"] = properties.map { props in Dictionary(uniqueKeysWithValues: names.map { ($0, normalize(props[$0]!, title: "\(title)_\($0)")) }) } ?? object["properties"] ?? [String: Any]()
            object["x-order"] = properties != nil ? names : (object["x-order"] ?? [String]())
            object["required"] = object["required"] ?? [String]()
            object["additionalProperties"] = false
        }
        if let items = object["items"] {
            object["items"] = normalize(items, title: "\(title)Item")
        }
        for (key, child) in object where key != "properties" && key != "items" {
            object[key] = normalize(child, title: title)
        }
        return object
    }
}

/// Rewrites JSON Schema into the subset `GenerationSchema` decodes: `"type"` must be a single
/// string, so nullable shapes like `["boolean", "null"]` (common in MCP tools) become optional properties.
enum AppleIntelligenceJSONSchemaSanitizer {
    static func sanitize(_ schema: [String: Any]) -> [String: Any] {
        sanitizeSchema(schema).schema
    }

    private static func sanitizeSchema(_ input: [String: Any]) -> (schema: [String: Any], nullable: Bool) {
        var object = input, nullable = (input["nullable"] as? Bool) == true
        for key in ["$schema", "$id", "$comment", "nullable"] {
            object.removeValue(forKey: key)
        }

        for key in ["anyOf", "oneOf"] {
            guard let branches = object[key] as? [Any] else { continue }
            var kept: [Any] = []
            for branch in branches {
                guard let dict = branch as? [String: Any] else { kept.append(branch); continue }
                if isNullOnly(dict) {
                    nullable = true; continue
                }
                let result = sanitizeSchema(dict)
                nullable = nullable || result.nullable
                kept.append(result.schema)
            }
            if kept.count == 1, let single = kept[0] as? [String: Any] {
                object.removeValue(forKey: key)
                object.merge(single) { parent, _ in parent } // Parent keys (description, title) win.
            } else {
                object[key] = kept.isEmpty ? nil : kept
            }
        }

        if let types = object["type"] as? [Any] {
            let names = types.compactMap { $0 as? String }, nonNull = names.filter { $0 != "null" }
            nullable = nullable || nonNull.count != names.count || names.isEmpty
            object["type"] = nonNull.first ?? "string"
        } else if object["type"] as? String == "null" {
            (nullable, object["type"]) = (true, "string")
        }
        if let values = object["enum"] as? [Any] {
            let nonNull = values.filter { !($0 is NSNull) }
            nullable = nullable || nonNull.count != values.count
            object["enum"] = nonNull
        }
        if var properties = object["properties"] as? [String: Any] {
            var optional: Set<String> = []
            for case let (name, property as [String: Any]) in properties {
                let result = sanitizeSchema(property)
                properties[name] = result.schema
                if result.nullable {
                    optional.insert(name)
                }
            }
            object["properties"] = properties
            if let required = object["required"] as? [Any] {
                object["required"] = required.compactMap { $0 as? String }.filter { properties[$0] != nil && !optional.contains($0) }
            }
        } else if object["type"] as? String != "object" {
            object.removeValue(forKey: "required")
        }
        if let items = object["items"] as? [String: Any] {
            object["items"] = sanitizeSchema(items).schema
        }
        for key in ["$defs", "definitions"] {
            if let defs = object[key] as? [String: Any] {
                object[key] = defs.mapValues { ($0 as? [String: Any]).map { sanitizeSchema($0).schema } ?? $0 }
            }
        }
        if object["type"] == nil {
            object["type"] = object["properties"] != nil ? "object" : (object["items"] != nil ? "array" : nil)
        }
        return (object, nullable)
    }

    private static func isNullOnly(_ schema: [String: Any]) -> Bool {
        switch schema["type"] {
        case let type as String: type == "null"
        case let types as [Any]: !types.isEmpty && types.allSatisfy { ($0 as? String) == "null" }
        default: false
        }
    }
}
