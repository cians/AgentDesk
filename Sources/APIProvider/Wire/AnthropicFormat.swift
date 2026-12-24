import AgentCore
import CryptoKit
import Foundation

/// Anthropic Messages.
///
/// Recent models accept a replayed thinking block only when everything before it is unchanged, so
/// the binding covers the system prompt and tools, and replay data is used only for the unbroken
/// run of latest messages that share the binding.
struct AnthropicFormat: WireFormat {
    let path = "/messages"

    func headers(key: String?) -> [String: String] {
        var headers = ["anthropic-version": "2023-06-01"]
        headers["x-api-key"] = key
        return headers
    }

    static func binding(for request: GenerationRequest) -> String {
        var hash = SHA256()
        hash.update(data: Data(request.system.utf8))
        for tool in request.tools {
            hash.update(data: Data(tool.name.utf8))
            hash.update(data: Data(tool.description.utf8))
            hash.update(data: canonicalData(tool.parameters))
        }
        let digest = hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
        return "messages|\(request.endpointID)|\(request.model)|\(digest)"
    }

    func body(for request: GenerationRequest) -> JSON {
        var body: JSON = [
            "model": request.model,
            "max_tokens": request.compatibility.maxTokens,
            "system": [cached(["type": "text", "text": request.system])] as [JSON],
            "messages": messages(for: request),
            "stream": true,
        ]
        if !request.tools.isEmpty {
            let tools: [JSON] = request.tools.map {
                ["name": $0.name, "description": $0.description, "input_schema": $0.parameters]
            }
            body = body.setting("tools", to: tools)
        }
        if let effort = request.effort {
            switch request.compatibility.thinking {
            case .adaptive:
                body = body
                    .setting("thinking", to: ["type": "adaptive", "display": "summarized"] as JSON)
                    .setting("output_config", to: ["effort": effort.rawValue] as JSON)
            case .budget:
                body = body.setting("thinking", to: [
                    "type": "enabled",
                    "budget_tokens": Self.budget(for: effort, maxTokens: request.compatibility.maxTokens),
                ] as JSON)
            case .off:
                break
            }
        }
        return body
    }

    static func budget(for effort: ReasoningEffort, maxTokens: Int) -> Int {
        let wanted = switch effort.rawValue {
        case "low": 2_048
        case "high": 16_384
        default: 8_192
        }
        // The budget must stay below `max_tokens`, and the service's minimum is 1024.
        return max(1_024, min(wanted, maxTokens - 1_024))
    }

    private func messages(for request: GenerationRequest) -> [JSON] {
        let binding = Self.binding(for: request)
        var firstReplayable = 0
        for (index, message) in request.messages.enumerated() {
            if case .assistant(let turn) = message, let replay = turn.replay, replay.binding != binding {
                firstReplayable = index + 1
            }
        }

        var output: [(role: String, content: [JSON])] = []
        func append(_ role: String, _ blocks: [JSON]) {
            guard !blocks.isEmpty else { return }
            // Tool results and the next prompt must share one user message.
            if output.last?.role == role {
                output[output.count - 1].content += blocks
            } else {
                output.append((role, blocks))
            }
        }

        var identifiers = IdentifierMap()
        for (index, message) in request.messages.enumerated() {
            switch message {
            case .user(let turn):
                let (text, images) = turn.adapted(toImageSupport: request.supportsImages)
                var blocks: [JSON] = images.map {
                    [
                        "type": "image",
                        "source": ["type": "base64", "media_type": $0.mediaType, "data": $0.base64] as JSON,
                    ]
                }
                if !text.allSatisfy(\.isWhitespace) { blocks.append(["type": "text", "text": text]) }
                append("user", blocks)
            case .assistant(let turn):
                if index >= firstReplayable, let replay = turn.replay, replay.binding == binding,
                   let blocks = replay.value.array {
                    for call in turn.toolCalls { identifiers.keep(call.id) }
                    append("assistant", blocks)
                } else {
                    var blocks: [JSON] = turn.text.allSatisfy(\.isWhitespace)
                        ? [] : [["type": "text", "text": turn.text]]
                    blocks += turn.toolCalls.map { call in
                        [
                            "type": "tool_use", "id": identifiers.assign(call.id), "name": call.name,
                            "input": call.input ?? [:],
                        ]
                    }
                    append("assistant", blocks)
                }
            case .toolResult(let result):
                append("user", [[
                    "type": "tool_result",
                    "tool_use_id": identifiers.current(result.callID),
                    "content": result.content.isEmpty ? "(no output)" : result.content,
                    "is_error": result.isError ? true : nil,
                ]])
            }
        }

        if let last = output.lastIndex(where: { $0.role == "user" }),
           let block = output[last].content.last {
            output[last].content[output[last].content.count - 1] = cached(block)
        }
        return output.map { ["role": $0.role, "content": $0.content] }
    }

    private func cached(_ block: JSON) -> JSON {
        block.setting("cache_control", to: ["type": "ephemeral"] as JSON)
    }

    /// Call IDs from other services may repeat or contain characters this API rejects.
    private struct IdentifierMap {
        private var used: Set<String> = []
        private var mapping: [String: String] = [:]

        mutating func keep(_ id: String) {
            used.insert(id)
            mapping[id] = id
        }

        mutating func assign(_ id: String) -> String {
            let clean = String(id.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") ? $0 : "_" })
            var candidate = clean.isEmpty ? "call" : clean
            var counter = 2
            while used.contains(candidate) {
                candidate = "\(clean)_\(counter)"
                counter += 1
            }
            used.insert(candidate)
            mapping[id] = candidate
            return candidate
        }

        func current(_ id: String) -> String { mapping[id] ?? id }
    }

    func adjusting(_ request: GenerationRequest, after error: ServiceError) -> GenerationRequest? {
        guard error.rejectsRequest else { return nil }
        var adjusted = request
        if let limit = Self.smallerOutputLimit(in: error, current: request.compatibility.maxTokens) {
            adjusted.compatibility.maxTokens = limit
        } else if request.messages.hasReplayData,
                  error.mentions("signature", "thinking block", "redacted_thinking", "bound to", "start with") {
            adjusted.messages = request.messages.removingReplayData()
        } else if request.effort != nil, request.compatibility.thinking != .off,
                  error.mentions("thinking", "adaptive", "output_config", "effort", "budget_tokens") {
            // Older models and compatible services only know a token budget, or neither form.
            adjusted.compatibility.thinking = request.compatibility.thinking == .adaptive ? .budget : .off
        } else {
            return nil
        }
        return adjusted
    }

    /// A limit that fits after the service rejected `max_tokens`. A maximum it names is applied
    /// once; room left by a long input shrinks as the conversation grows.
    static func smallerOutputLimit(in error: ServiceError, current: Int) -> Int? {
        guard let message = error.serviceMessage, message.localizedCaseInsensitiveContains("max_tokens")
        else { return nil }
        // "input length and max_tokens exceed context limit: 1000 + 32000 > 32768"
        if let match = message.firstMatch(of: /(\d+) \+ (\d+) > (\d+)/),
           let input = Int(match.1), let window = Int(match.3) {
            return window - input >= 1_024 && window - input < current ? window - input : nil
        }
        guard current == Compatibility().maxTokens, !error.isContextOverflow else { return nil }
        return message.matches(of: /\d+/)
            .compactMap { Int($0.0) }
            .filter { $0 >= 256 && $0 < current }
            .max()
    }

    func makeDecoder(for request: GenerationRequest) -> any ResponseDecoder {
        Decoder(binding: Self.binding(for: request))
    }

    struct Decoder: ResponseDecoder {
        let binding: String
        /// Content blocks as received; they are sent back unchanged.
        private var blocks: [Int: JSON] = [:]
        private var partialInput: [Int: String] = [:]
        private var inputTokens: Int?
        private var outputTokens: Int?
        private var stopReason: String?
        private var isStopped = false

        init(binding: String) {
            self.binding = binding
        }

        mutating func decode(_ event: SSEEvent) throws -> [StreamDelta] {
            guard let message = try? JSON(parsing: event.data) else { return [] }
            let index = message["index"].int ?? 0
            switch message["type"].string ?? event.name {
            case "message_start":
                record(usage: message["message"]["usage"])
            case "content_block_start":
                let block = message["content_block"]
                blocks[index] = block
                switch block["type"].string {
                case "text":
                    if let text = block["text"].string, !text.isEmpty { return [.text(text)] }
                case "tool_use":
                    return [.toolInput]
                default:
                    break
                }
            case "content_block_delta":
                return apply(message["delta"], to: index)
            case "content_block_stop":
                finishInput(of: index)
            case "message_delta":
                stopReason = message["delta"]["stop_reason"].string ?? stopReason
                record(usage: message["usage"])
            case "message_stop":
                isStopped = true
            case "error":
                throw ServiceError(streamError: message["error"])
            default:
                break
            }
            return []
        }

        private mutating func apply(_ delta: JSON, to index: Int) -> [StreamDelta] {
            guard let block = blocks[index] else { return [] }
            func extend(_ key: String, with part: String) {
                blocks[index] = block.setting(key, to: (block[key].string ?? "") + part)
            }
            switch delta["type"].string {
            case "text_delta":
                let part = delta["text"].string ?? ""
                extend("text", with: part)
                return [.text(part)]
            case "thinking_delta":
                let part = delta["thinking"].string ?? ""
                extend("thinking", with: part)
                return part.isEmpty ? [] : [.reasoning(part)]
            case "signature_delta":
                extend("signature", with: delta["signature"].string ?? "")
            case "input_json_delta":
                partialInput[index, default: ""] += delta["partial_json"].string ?? ""
                return [.toolInput]
            default:
                break
            }
            return []
        }

        private mutating func finishInput(of index: Int) {
            guard let raw = partialInput[index], !raw.isEmpty, let block = blocks[index] else { return }
            let parsed = try? JSON(parsing: raw)
            blocks[index] = block.setting("input", to: parsed?.object != nil ? parsed : [:])
        }

        /// Input arrives in three parts when the prompt cache is involved.
        private mutating func record(usage: JSON) {
            if let fresh = usage["input_tokens"].int {
                let total = fresh
                    + (usage["cache_creation_input_tokens"].int ?? 0)
                    + (usage["cache_read_input_tokens"].int ?? 0)
                // Later events may repeat the counts as zero.
                if total > 0 { inputTokens = total }
            }
            outputTokens = usage["output_tokens"].int ?? outputTokens
        }

        func response() -> ModelResponse? {
            guard isStopped || stopReason != nil else { return nil }
            var response = ModelResponse(inputTokens: inputTokens, outputTokens: outputTokens)
            var content: [JSON] = []
            for (index, block) in blocks.sorted(by: { $0.key < $1.key }) {
                switch block["type"].string {
                case "text":
                    let text = block["text"].string ?? ""
                    response.text += text
                    if text.allSatisfy(\.isWhitespace) { continue }
                case "tool_use":
                    let id = block["id"].string.flatMap { $0.isEmpty ? nil : $0 } ?? ToolRequest.generatedID()
                    let raw = partialInput[index] ?? ""
                    response.toolCalls.append(ToolRequest(
                        id: id, name: block["name"].string ?? "",
                        arguments: raw.isEmpty ? (block["input"].object == nil ? "" : block["input"].text) : raw
                    ))
                    content.append(block.setting("id", to: id))
                    continue
                default:
                    break
                }
                content.append(block)
            }
            if !content.isEmpty {
                response.replay = ReplayData(binding: binding, value: JSON(content))
            }
            response.stopReason = switch stopReason {
            case "max_tokens", "model_context_window_exceeded": .length
            case "refusal": .refused
            default: .finished
            }
            return response
        }
    }
}
