@preconcurrency internal import MLX
@preconcurrency internal import MLXLLM
@preconcurrency internal import MLXLMCommon
@preconcurrency internal import MLXVLM
internal import Tokenizers
import Foundation

@available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
public enum MLXModelKind: Equatable, Sendable { case llm, vlm }

@available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
public actor MLXModelCoordinator {
    public nonisolated static let shared = MLXModelCoordinator()

    public nonisolated static func clearMemoryCache() {
        MLX.Memory.clearCache()
    }

    private enum CacheState {
        case empty
        case loading(directory: URL, kind: MLXModelKind, task: Task<ModelContainer, Error>)
        case loaded(directory: URL, kind: MLXModelKind, container: ModelContainer)
    }

    private let tokenizerLoader: any TokenizerLoader
    private var state: CacheState = .empty

    init(tokenizerLoader: any TokenizerLoader = DefaultMLXTokenizerLoader()) {
        self.tokenizerLoader = tokenizerLoader
    }

    func container(for configuration: ModelConfiguration, kind: MLXModelKind) async throws -> ModelContainer {
        guard case let .directory(directory) = configuration.id else {
            throw NSError(
                domain: "ChatClientKit.MLXModelCoordinator", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "ChatClientKit currently supports loading MLX models from a local directory only."]
            )
        }

        switch state {
        case let .loaded(dir, cachedKind, container) where dir == directory && cachedKind == kind: return container
        case let .loading(dir, cachedKind, task) where dir == directory && cachedKind == kind: return try await task.value
        case .loading, .loaded: clearCache()
        case .empty: break
        }

        let tokenizerLoader = self.tokenizerLoader
        let task = Task<ModelContainer, Error> {
            switch kind {
            case .llm: try await LLMModelFactory.shared.loadContainer(from: directory, using: tokenizerLoader)
            case .vlm: try await VLMModelFactory.shared.loadContainer(from: directory, using: tokenizerLoader)
            }
        }
        state = .loading(directory: directory, kind: kind, task: task)

        do {
            let container = try await task.value
            // Re-check after suspension: a concurrent reset() or model switch may have superseded this load.
            if case let .loading(_, _, currentTask) = state, currentTask == task {
                state = .loaded(directory: directory, kind: kind, container: container)
            }
            return container
        } catch {
            if case let .loading(_, _, currentTask) = state, currentTask == task {
                state = .empty
            }
            throw error
        }
    }

    public func reset() async {
        clearCache()
    }

    private func clearCache() {
        if case let .loading(_, _, task) = state {
            task.cancel()
        }
        state = .empty
    }
}

struct DefaultMLXTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        try TokenizerBridge(upstream: await AutoTokenizer.from(directory: directory))
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    var bosToken: String? {
        upstream.bosToken
    }

    var eosToken: String? {
        upstream.eosToken
    }

    var unknownToken: String? {
        upstream.unknownToken
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
    }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
