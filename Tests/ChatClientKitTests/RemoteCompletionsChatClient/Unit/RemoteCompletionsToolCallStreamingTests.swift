@testable import ChatClientKit
import Foundation
import Testing

struct CompletionsToolCallStreamCase: Sendable, CustomTestStringConvertible {
    let label: String; let ids: [String]?; let names, args, payloads: [String]
    var testDescription: String {
        label
    }

    init(_ label: String, ids: [String]? = nil, names: [String], args: [String], payloads: [String]) {
        (self.label, self.ids, self.names, self.args, self.payloads) = (label, ids, names, args, payloads)
    }

    func verify(model: String) async throws {
        let calls = try await TestHelpers.streamCompletionsChunks(payloads: payloads, model: model).compactMap(\.toolValue)
        #expect(calls.map(\.name) == names && calls.map(\.args) == args)
        if let ids {
            #expect(calls.map(\.id) == ids)
        }
    }
}

/// Streamed tool calls as local OpenAI-compatible servers emit them (captured on Apple Silicon
/// with Qwen3.5-0.8B-4bit / qwen3_coder parser, or built directly from server delta writers).
struct OpenAICompatibleServerToolCallTests {
    static let cases: [CompletionsToolCallStreamCase] = [
        // oMLX v0.8.1 (jundot/omlx, omlx/server.py): whole call in one delta, then finish_reason: tool_calls
        .init("oMLX single call", ids: ["call_90515e47"], names: ["get_weather"], args: [#"{"city": "Tokyo", "unit": "celsius"}"#], payloads: [
            #"{"id":"chatcmpl-3fb21a19","object":"chat.completion.chunk","created":1795232943,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#,
            #"{"id":"chatcmpl-3fb21a19","object":"chat.completion.chunk","created":1795232943,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"role":"assistant"}}]}"#,
            #"{"id":"chatcmpl-3fb21a19","object":"chat.completion.chunk","created":1795232944,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_90515e47","type":"function","function":{"name":"get_weather","arguments":"{\"city\": \"Tokyo\", \"unit\": \"celsius\"}"}}]}}]}"#,
            #"{"id":"chatcmpl-3fb21a19","object":"chat.completion.chunk","created":1795232944,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#,
        ]),
        // oMLX v0.8.1 with stream_options.include_usage: trailing usage chunk with empty choices
        .init("oMLX call followed by usage chunk", ids: ["call_5056b1bd"], names: ["web_search"], args: [#"{"query": "latest Swift release 2026 date"}"#], payloads: [
            #"{"id":"chatcmpl-796bcf34","object":"chat.completion.chunk","created":1795232944,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#,
            #"{"id":"chatcmpl-796bcf34","object":"chat.completion.chunk","created":1795232944,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"role":"assistant"}}]}"#,
            #"{"id":"chatcmpl-796bcf34","object":"chat.completion.chunk","created":1795232944,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_5056b1bd","type":"function","function":{"name":"web_search","arguments":"{\"query\": \"latest Swift release 2026 date\"}"}}]}}]}"#,
            #"{"id":"chatcmpl-796bcf34","object":"chat.completion.chunk","created":1795232944,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#,
            #"{"id":"chatcmpl-796bcf34","object":"chat.completion.chunk","created":1795232944,"model":"Qwen3.5-0.8B-4bit","choices":[],"usage":{"prompt_tokens":284,"completion_tokens":33,"total_tokens":317,"input_tokens":284,"output_tokens":33,"prompt_tokens_details":{"cached_tokens":0},"completion_tokens_details":{"reasoning_tokens":0}}}"#,
        ]),
        // oMLX: parallel calls numbered by index (first captured, second built from source)
        .init("oMLX parallel calls", ids: ["call_0af93578", "call_1be04c61"], names: ["get_weather", "get_weather"], args: [#"{"city": "Tokyo"}"#, #"{"city": "Paris"}"#], payloads: [
            #"{"id":"chatcmpl-b5eadcd3","object":"chat.completion.chunk","created":1795232940,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"role":"assistant"}}]}"#,
            #"{"id":"chatcmpl-b5eadcd3","object":"chat.completion.chunk","created":1795232943,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_0af93578","type":"function","function":{"name":"get_weather","arguments":"{\"city\": \"Tokyo\"}"}}]}}]}"#,
            #"{"id":"chatcmpl-b5eadcd3","object":"chat.completion.chunk","created":1795232943,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_1be04c61","type":"function","function":{"name":"get_weather","arguments":"{\"city\": \"Paris\"}"}}]}}]}"#,
            #"{"id":"chatcmpl-b5eadcd3","object":"chat.completion.chunk","created":1795232943,"model":"Qwen3.5-0.8B-4bit","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#,
        ]),
        // mlx-lm mlx_lm.server (2d4df8d ToolCallFormatter): UUID ids, repeated role, interleaved content
        .init("mlx-lm parallel calls", ids: ["1df7552f-172e-427f-a7ef-25d50551679d", "ef0f584e-800a-40ec-a6fe-8959a55afac6"], names: ["get_weather", "get_weather"], args: [#"{"city": "Tokyo"}"#, #"{"city": "Paris"}"#], payloads: [
            #"{"id": "chatcmpl-45f91445", "object": "chat.completion.chunk", "model": "Qwen3.5-0.8B-4bit", "created": 1795232947, "choices": [{"index": 0, "finish_reason": null, "delta": {"role": "assistant", "content": "\n\n"}}]}"#,
            #"{"id": "chatcmpl-45f91445", "object": "chat.completion.chunk", "model": "Qwen3.5-0.8B-4bit", "created": 1795232947, "choices": [{"index": 0, "finish_reason": null, "delta": {"role": "assistant", "tool_calls": [{"function": {"name": "get_weather", "arguments": "{\"city\": \"Tokyo\"}"}, "type": "function", "id": "1df7552f-172e-427f-a7ef-25d50551679d", "index": 0}]}}]}"#,
            #"{"id": "chatcmpl-45f91445", "object": "chat.completion.chunk", "model": "Qwen3.5-0.8B-4bit", "created": 1795232947, "choices": [{"index": 0, "finish_reason": null, "delta": {"role": "assistant", "content": "\n"}}]}"#,
            #"{"id": "chatcmpl-45f91445", "object": "chat.completion.chunk", "model": "Qwen3.5-0.8B-4bit", "created": 1795232947, "choices": [{"index": 0, "finish_reason": null, "delta": {"role": "assistant", "tool_calls": [{"function": {"name": "get_weather", "arguments": "{\"city\": \"Paris\"}"}, "type": "function", "id": "ef0f584e-800a-40ec-a6fe-8959a55afac6", "index": 1}]}}]}"#,
            #"{"id": "chatcmpl-45f91445", "object": "chat.completion.chunk", "model": "Qwen3.5-0.8B-4bit", "created": 1795232947, "choices": [{"index": 0, "finish_reason": "tool_calls", "delta": {"role": "assistant"}}]}"#,
            #"{"id": "chatcmpl-45f91445", "object": "chat.completion", "model": "Qwen3.5-0.8B-4bit", "created": 1795232947, "choices": [], "usage": {"prompt_tokens": 278, "completion_tokens": 107, "total_tokens": 385}}"#,
        ]),
        // vLLM (hermes_tool_parser.py, streaming.py): header delta then index + arguments fragments
        .init("vLLM header then argument fragments", ids: ["chatcmpl-tool-8a1f", "chatcmpl-tool-9b20"], names: ["get_weather", "get_weather"], args: [#"{"city": "Tokyo"}"#, #"{"city": "Paris"}"#], payloads: [
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"chatcmpl-tool-8a1f","type":"function","function":{"name":"get_weather"}}]}}]}"#,
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"city\": "}}]}}]}"#,
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Tokyo\"}"}}]}}]}"#,
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"chatcmpl-tool-9b20","type":"function","function":{"name":"get_weather"}}]}}]}"#,
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{\"city\": \"Paris\"}"}}]}}]}"#,
            #"{"choices":[{"index":0,"delta":{"content":""},"finish_reason":"tool_calls"}]}"#,
        ]),
        // llama.cpp (server-chat.cpp): id/type/name only on change, arguments as text diffs
        .init("llama.cpp diffs", ids: ["Xk2fQp9aLmN0"], names: ["get_weather"], args: [#"{"city":"Tokyo"}"#], payloads: [
            #"{"choices":[{"finish_reason":null,"index":0,"delta":{"tool_calls":[{"index":0,"id":"Xk2fQp9aLmN0","type":"function","function":{"name":"get_weather","arguments":"{\""}}]}}]}"#,
            #"{"choices":[{"finish_reason":null,"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"city\":"}}]}}]}"#,
            #"{"choices":[{"finish_reason":null,"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Tokyo\"}"}}]}}]}"#,
            #"{"choices":[{"finish_reason":"tool_calls","index":0,"delta":{}}]}"#,
        ]),
        // llama.cpp (common/chat.cpp): partially parsed name grows with the same id
        .init("llama.cpp growing name", ids: ["Xk2fQp9aLmN0"], names: ["get_weather"], args: [#"{"city":"Tokyo"}"#], payloads: [
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"Xk2fQp9aLmN0","type":"function","function":{"name":"get_wea"}}]}}]}"#,
            #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"Xk2fQp9aLmN0","type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Tokyo\"}"}}]}}]}"#,
        ]),
        // Ollama (openai/openai.go ToToolCalls): whole calls, call_ ids, per-call index, content:"" alongside
        .init("Ollama whole calls", ids: ["call_k3n2m1", "call_p8q7r6"], names: ["get_weather", "get_weather"], args: [#"{"city":"Tokyo"}"#, #"{"city":"Paris"}"#], payloads: [
            #"{"id":"chatcmpl-62","object":"chat.completion.chunk","created":1795232947,"model":"qwen3-coder","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"role":"assistant","content":"","tool_calls":[{"id":"call_k3n2m1","index":0,"type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Tokyo\"}"}},{"id":"call_p8q7r6","index":1,"type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Paris\"}"}}]},"finish_reason":null}]}"#,
            #"{"id":"chatcmpl-62","object":"chat.completion.chunk","created":1795232947,"model":"qwen3-coder","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":"tool_calls"}]}"#,
        ]),
        // Server repeating the same id and name on every fragment
        .init("repeated id and name", ids: ["call_a"], names: ["get_weather"], args: [#"{"city":"Tokyo"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"get_weather","arguments":"{\"city\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"get_weather","arguments":"\"Tokyo\""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"get_weather","arguments":"}"}}]}}]}"#,
        ]),
        // Server without ids repeating the name on every fragment
        .init("repeated name without ids", names: ["get_weather"], args: [#"{"city":"Tokyo"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"type":"function","function":{"name":"get_weather","arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"type":"function","function":{"name":"get_weather","arguments":"{\"city\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"type":"function","function":{"name":"get_weather","arguments":"\"Tokyo\"}"}}]}}]}"#,
        ]),
        // Server minting a fresh id per fragment where only the first fragment names the tool
        .init("fresh id on unnamed fragments", ids: ["call_1"], names: ["get_weather"], args: [#"{"city":"Tokyo"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"get_weather","arguments":"{\"city\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_2","type":"function","function":{"arguments":"\"Tokyo\"}"}}]}}]}"#,
        ]),
        // Id on first fragment followed by empty id and empty name
        .init("empty id and name on later fragments", ids: ["call_a"], names: ["get_weather"], args: [#"{"city":"Tokyo"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"get_weather","arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"","function":{"name":"","arguments":"{\"city\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"","function":{"name":"","arguments":"\"Tokyo\"}"}}]}}]}"#,
        ]),
        // Whole call followed by empty deltas for the same call
        .init("whole call followed by empty deltas", ids: ["call_a"], names: ["get_weather"], args: [#"{"city":"Tokyo"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Tokyo\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","function":{}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ]),
        // Without ids, a repeated name after complete JSON arguments starts a new call (Gemini-style)
        .init("repeated name after complete args", names: ["get_weather", "get_weather"], args: [#"{"city":"Tokyo"}"#, #"{"city":"Paris"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Tokyo\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Paris\"}"}}]}}]}"#,
        ]),
    ]

    @Test(arguments: cases)
    func `OpenAI-compatible server tool-call stream`(_ testCase: CompletionsToolCallStreamCase) async throws {
        try await testCase.verify(model: "local-test")
    }
}

/// Parallel tool calls in one chat-completions stream must stay separate regardless of numbering
/// (Gemini omits `tool_calls[].index`; other servers reuse index 0 and distinguish calls by `id`).
struct ParallelToolCallStreamingTests {
    static let signature = "CsQBAXLI2nw+test/signature=="

    static let parallelCases: [CompletionsToolCallStreamCase] = [
        .init("shared index zero with distinct ids", ids: ["call_a", "call_b"], names: ["web_search", "web_search"], args: [#"{"query":"a"}"#, #"{"query":"b"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"web_search","arguments":"{\"query\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_b","type":"function","function":{"name":"web_search","arguments":"{\"query\":\"b\"}"}}]}}]}"#,
        ]),
        .init("several whole calls in one delta", ids: ["call_a", "call_b"], names: ["web_search", "scrape_web_page"], args: ["{}", #"{"url":"u"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"id":"call_a","type":"function","function":{"name":"web_search","arguments":"{}"}},{"id":"call_b","type":"function","function":{"name":"scrape_web_page","arguments":"{\"url\":\"u\"}"}}]}}]}"#,
        ]),
        .init("OpenAI indexed fragments", ids: ["call_a", "call_b"], names: ["web_search", "scrape_web_page"], args: [#"{"query":"a"}"#, #"{"url":"u"}"#], payloads: [
            #"{"choices":[{"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"web_search","arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"query\""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":":\"a\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","type":"function","function":{"name":"scrape_web_page","arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{\"url\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"\"u\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ]),
        .init("fragments repeating their id", ids: ["call_a"], names: ["web_search"], args: [#"{"query":"a"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"web_search","arguments":"{\"query\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","function":{"arguments":"\"a\"}"}}]}}]}"#,
        ]),
        .init("unindexed argument fragments", ids: ["call_a"], names: ["web_search"], args: [#"{"query":"a"}"#], payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"id":"call_a","type":"function","function":{"name":"web_search","arguments":"{\"query\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"\"a\"}"}}]}}]}"#,
        ]),
    ]

    @Test(arguments: parallelCases)
    func `Parallel tool-call stream keeps calls separate and joins fragments`(_ testCase: CompletionsToolCallStreamCase) async throws {
        try await testCase.verify(model: "gemini-test")
    }

    @Test
    func `Gemini calls without index stay apart`() async throws {
        let calls = try await TestHelpers.streamCompletionsChunks(payloads: [
            #"{"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"id":"function-call-1","type":"function","function":{"name":"web_search","arguments":"{\"query\":\"Singapore news\",\"reason\":\"latest\"}"},"extra_content":{"google":{"thought_signature":"\#(Self.signature)"}}}]}}]}"#,
            #"{"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"id":"function-call-2","type":"function","function":{"name":"scrape_web_page","arguments":"{\"reason\":\"read\",\"url\":\"https://www.gov.sg\"}"}}]},"finish_reason":"stop"}]}"#,
        ], model: "gemini-test").compactMap(\.toolValue)

        #expect(calls.map(\.name) == ["web_search", "scrape_web_page"] && calls.map(\.id) == ["function-call-1", "function-call-2"])
        #expect(calls.map(\.args) == [#"{"query":"Singapore news","reason":"latest"}"#, #"{"reason":"read","url":"https://www.gov.sg"}"#])
        // Gemini signs only the first call of a step.
        #expect(calls.first?.extraFields == ["extra_content": ["google": ["thought_signature": .string(Self.signature)]]])
        #expect(calls.last?.extraFields == nil)
    }

    @Test
    func `Calls of the same tool without index or id stay apart`() async throws {
        let calls = try await TestHelpers.streamCompletionsChunks(payloads: [
            #"{"choices":[{"delta":{"tool_calls":[{"id":"","type":"function","function":{"name":"web_search","arguments":"{\"query\":\"a\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"type":"function","function":{"name":"web_search","arguments":"{\"query\":\"b\"}"}}]}}]}"#,
        ], model: "gemini-test").compactMap(\.toolValue)

        #expect(calls.map(\.name) == ["web_search", "web_search"] && calls.map(\.args) == [#"{"query":"a"}"#, #"{"query":"b"}"#])
        #expect(Set(calls.map(\.id)).count == 2)
    }
}
