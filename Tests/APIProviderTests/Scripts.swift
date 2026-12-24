import AgentCore
import Foundation

/// A tool call the scripted model makes. `arguments` is the JSON text it writes.
struct ScriptedCall {
    var id: String
    var name: String
    var arguments: String

    init(_ name: String, _ arguments: JSON, id: String = "call_\(UUID().uuidString.prefix(8))") {
        self.id = id
        self.name = name
        arguments.isNull ? (self.arguments = "") : (self.arguments = arguments.text)
    }
}

func sse(_ data: JSON, event: String? = nil) -> String {
    (event.map { "event: \($0)\n" } ?? "") + "data: \(data.text)\n\n"
}

/// Chat Completions stream.
enum Chat {
    static func chunk(_ delta: JSON, finish: String? = nil) -> String {
        sse(["choices": [["index": 0, "delta": delta, "finish_reason": finish] as JSON] as JSON])
    }

    static func usage(_ prompt: Int, _ completion: Int) -> String {
        sse(["choices": [] as [JSON], "usage": ["prompt_tokens": prompt, "completion_tokens": completion] as JSON])
    }

    static let done = "data: [DONE]\n\n"

    static func text(_ parts: String..., usage: (Int, Int) = (100, 10)) -> Reply {
        .stream(parts.map { chunk(["content": $0]) } + [chunk([:], finish: "stop"), Self.usage(usage.0, usage.1), done])
    }

    static func calls(_ calls: [ScriptedCall], reasoning: String? = nil, usage: (Int, Int) = (100, 10)) -> Reply {
        var events: [String] = []
        if let reasoning { events.append(chunk(["reasoning_content": reasoning])) }
        for (index, call) in calls.enumerated() {
            events.append(chunk(["tool_calls": [[
                "index": index, "id": call.id, "type": "function",
                "function": ["name": call.name, "arguments": ""] as JSON,
            ] as JSON] as JSON]))
        }
        for (index, call) in calls.enumerated() {
            events.append(chunk(["tool_calls": [[
                "index": index, "function": ["arguments": call.arguments] as JSON,
            ] as JSON] as JSON]))
        }
        return .stream(events + [chunk([:], finish: "tool_calls"), Self.usage(usage.0, usage.1), done])
    }
}

/// Messages stream.
enum Messages {
    static func event(_ type: String, _ fields: JSON = [:]) -> String {
        sse(fields.setting("type", to: type), event: type)
    }

    static func start(input: Int = 50, cacheRead: Int = 0) -> String {
        event("message_start", ["message": [
            "usage": ["input_tokens": input, "cache_read_input_tokens": cacheRead, "output_tokens": 1] as JSON,
        ] as JSON])
    }

    static func block(_ index: Int, _ block: JSON, deltas: [JSON]) -> [String] {
        [event("content_block_start", ["index": index, "content_block": block])]
            + deltas.map { event("content_block_delta", ["index": index, "delta": $0]) }
            + [event("content_block_stop", ["index": index])]
    }

    static func end(_ reason: String, output: Int = 10) -> [String] {
        [
            event("message_delta", [
                "delta": ["stop_reason": reason] as JSON, "usage": ["output_tokens": output] as JSON,
            ]),
            event("message_stop"),
        ]
    }

    static func reply(thinking: String? = nil, text: String? = nil, calls: [ScriptedCall] = []) -> Reply {
        var events = [start()]
        var index = 0
        if let thinking {
            events += block(index, ["type": "thinking", "thinking": "", "signature": ""], deltas: [
                ["type": "thinking_delta", "thinking": thinking],
                ["type": "signature_delta", "signature": "sig-\(thinking.count)"],
            ])
            index += 1
        }
        if let text {
            events += block(index, ["type": "text", "text": ""], deltas: [["type": "text_delta", "text": text]])
            index += 1
        }
        for call in calls {
            let middle = call.arguments.index(call.arguments.startIndex, offsetBy: call.arguments.count / 2)
            events += block(
                index, ["type": "tool_use", "id": call.id, "name": call.name, "input": [:] as JSON],
                deltas: [String(call.arguments[..<middle]), String(call.arguments[middle...])].map {
                    ["type": "input_json_delta", "partial_json": $0]
                }
            )
            index += 1
        }
        return .stream(events + end(calls.isEmpty ? "end_turn" : "tool_use"))
    }
}

/// Responses stream.
enum Responses {
    static func event(_ type: String, _ fields: JSON) -> String {
        sse(fields.setting("type", to: type), event: type)
    }

    static func reply(reasoning: String? = nil, text: String? = nil, calls: [ScriptedCall] = []) -> Reply {
        var events: [String] = []
        var items: [JSON] = []
        if let reasoning {
            events.append(event("response.reasoning_summary_text.delta", ["delta": reasoning]))
            items.append([
                "type": "reasoning", "id": "rs_1", "summary": [] as [JSON], "encrypted_content": "sealed",
            ])
        }
        if let text {
            events.append(event("response.output_text.delta", ["delta": text]))
            items.append([
                "type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": text] as JSON] as JSON,
            ])
        }
        for call in calls {
            events.append(event("response.function_call_arguments.delta", ["delta": call.arguments]))
            items.append([
                "type": "function_call", "call_id": call.id, "name": call.name, "arguments": call.arguments,
            ])
        }
        events += items.map { event("response.output_item.done", ["item": $0]) }
        events.append(event("response.completed", ["response": [
            "usage": ["input_tokens": 80, "output_tokens": 20] as JSON,
        ] as JSON]))
        return .stream(events)
    }
}
