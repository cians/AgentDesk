import AgentCore
import Foundation

/// OpenAI Chat Completions, the protocol most third-party services imitate.
struct OpenAIChatFormat: WireFormat {
    let path = "/chat/completions"

    func headers(key: String?) -> [String: String] { Self.bearer(key) }

    static func binding(for request: GenerationRequest) -> String {
        "chat|\(request.endpointID)|\(request.model)"
    }

    func body(for request: GenerationRequest) -> JSON {
        let binding = Self.binding(for: request)
        var messages: [JSON] = [["role": "system", "content": request.system]]
        for message in request.messages {
            switch message {
            case .user(let turn):
                messages.append(userMessage(turn, supportsImages: request.supportsImages))
            case .assistant(let turn):
                guard !turn.text.isEmpty || !turn.toolCalls.isEmpty else { continue }
                messages.append(assistantMessage(turn, binding: binding))
            case .toolResult(let result):
                messages.append(["role": "tool", "tool_call_id": result.callID, "content": result.content])
            }
        }

        var body: JSON = [
            "model": request.model,
            "messages": messages,
            "stream": true,
            "reasoning_effort": request.effort?.rawValue,
        ]
        if request.compatibility.sendsStreamOptions {
            body = body.setting("stream_options", to: ["include_usage": true] as JSON)
        }
        if !request.tools.isEmpty {
            let tools: [JSON] = request.tools.map { tool in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name, "description": tool.description, "parameters": tool.parameters,
                    ] as JSON,
                ]
            }
            body = body.setting("tools", to: tools)
        }
        return body
    }

    private func userMessage(_ turn: UserTurn, supportsImages: Bool) -> JSON {
        let (text, images) = turn.adapted(toImageSupport: supportsImages)
        guard !images.isEmpty else { return ["role": "user", "content": text] }
        var parts: [JSON] = text.isEmpty ? [] : [["type": "text", "text": text]]
        parts += images.map { ["type": "image_url", "image_url": ["url": $0.dataURL] as JSON] }
        return ["role": "user", "content": parts]
    }

    private func assistantMessage(_ turn: AssistantTurn, binding: String) -> JSON {
        var message: JSON = ["role": "assistant", "content": turn.text.isEmpty ? JSON.null : JSON(turn.text)]
        guard !turn.toolCalls.isEmpty else { return message }

        let replay = turn.replay?.binding == binding ? turn.replay?.value ?? .null : .null
        let calls: [JSON] = turn.toolCalls.map { call in
            var entry: JSON = [
                "id": call.id,
                "type": "function",
                "function": ["name": call.name, "arguments": call.replayableArguments] as JSON,
            ]
            // Gemini's compatible endpoint keeps its thought signature here and rejects calls without it.
            let extra = replay["extra_content"][call.id]
            if !extra.isNull { entry = entry.setting("extra_content", to: extra) }
            return entry
        }
        message = message.setting("tool_calls", to: calls)
        // DeepSeek-style services require the reasoning of a tool-calling message to come back, and
        // some reject it on any other message.
        for field in Decoder.reasoningFields where !replay[field].isNull {
            message = message.setting(field, to: replay[field])
        }
        return message
    }

    func adjusting(_ request: GenerationRequest, after error: ServiceError) -> GenerationRequest? {
        guard error.rejectsRequest, request.compatibility.sendsStreamOptions,
              error.mentions("stream_options", "include_usage")
        else { return nil }
        var adjusted = request
        adjusted.compatibility.sendsStreamOptions = false
        return adjusted
    }

    func makeDecoder(for request: GenerationRequest) -> any ResponseDecoder {
        Decoder(binding: Self.binding(for: request))
    }

    struct Decoder: ResponseDecoder {
        static let reasoningFields = ["reasoning_content", "reasoning"]

        private struct Call {
            var index: Int?
            var id = ""
            var name = ""
            var arguments = ""
            var extra: JSON = .null
        }

        let binding: String
        private var text = ""
        private var reasoning = ""
        private var reasoningField: String?
        private var calls: [Call] = []
        private var inputTokens: Int?
        private var outputTokens: Int?
        private var finishReason: String?
        private var isDone = false

        init(binding: String) {
            self.binding = binding
        }

        mutating func decode(_ event: SSEEvent) throws -> [StreamDelta] {
            if event.data == "[DONE]" {
                isDone = true
                return []
            }
            guard let chunk = try? JSON(parsing: event.data) else { return [] }
            if !chunk["error"].isNull { throw ServiceError(streamError: chunk["error"]) }

            let usage = chunk["usage"]
            inputTokens = usage["prompt_tokens"].int ?? inputTokens
            outputTokens = usage["completion_tokens"].int ?? outputTokens

            let choice = chunk["choices"][0]
            finishReason = choice["finish_reason"].string ?? finishReason
            let delta = choice["delta"]
            var deltas: [StreamDelta] = []
            for field in Self.reasoningFields {
                guard let part = delta[field].string, !part.isEmpty else { continue }
                reasoningField = field
                reasoning += part
                deltas.append(.reasoning(part))
                break
            }
            if let part = delta["content"].string ?? delta["refusal"].string, !part.isEmpty {
                text += part
                deltas.append(.text(part))
            }
            for fragment in delta["tool_calls"].array ?? [] {
                merge(fragment)
                deltas.append(.toolInput)
            }
            return deltas
        }

        /// Fragments of parallel calls interleave and are told apart by `index`. Some services omit
        /// it or send 0 for every call, so a new name under a new ID also starts a new call.
        private mutating func merge(_ fragment: JSON) {
            let index = fragment["index"].int
            let id = fragment["id"].string ?? ""
            let function = fragment["function"]
            let candidate = index == nil ? calls.indices.last : calls.lastIndex { $0.index == index }
            let isAnotherCall = candidate.map { position in
                !id.isEmpty && !calls[position].id.isEmpty && id != calls[position].id
                    && !(function["name"].string ?? "").isEmpty
            } ?? true
            if isAnotherCall { calls.append(Call(index: index)) }
            let position = isAnotherCall ? calls.count - 1 : candidate ?? 0
            if !id.isEmpty { calls[position].id = id }
            // Some services repeat the whole name in every fragment, so never concatenate it.
            if calls[position].name.isEmpty { calls[position].name = function["name"].string ?? "" }
            let arguments = function["arguments"]
            if let part = arguments.string {
                calls[position].arguments += part
            } else if arguments.object != nil {
                calls[position].arguments = arguments.text
            }
            if !fragment["extra_content"].isNull { calls[position].extra = fragment["extra_content"] }
        }

        func response() -> ModelResponse? {
            guard isDone || finishReason != nil else { return nil }
            var response = ModelResponse(text: text, inputTokens: inputTokens, outputTokens: outputTokens)
            var extras: [String: JSON] = [:]
            response.toolCalls = calls.map { call in
                let id = call.id.isEmpty ? ToolRequest.generatedID() : call.id
                if !call.extra.isNull { extras[id] = call.extra }
                return ToolRequest(id: id, name: call.name, arguments: call.arguments)
            }
            if !response.toolCalls.isEmpty, reasoningField != nil || !extras.isEmpty {
                var replay: JSON = [:]
                if let reasoningField { replay = replay.setting(reasoningField, to: reasoning) }
                if !extras.isEmpty { replay = replay.setting("extra_content", to: extras) }
                response.replay = ReplayData(binding: binding, value: replay)
            }
            response.stopReason = switch finishReason {
            case "length": .length
            case "content_filter": .refused
            default: .finished
            }
            return response
        }
    }
}
