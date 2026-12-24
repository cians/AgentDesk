import AgentCore
import Foundation

/// OpenAI Responses, used statelessly (`store: false`): the whole history goes with every request,
/// including reasoning items, which travel encrypted.
struct OpenAIResponsesFormat: WireFormat {
    let path = "/responses"

    func headers(key: String?) -> [String: String] { Self.bearer(key) }

    static func binding(for request: GenerationRequest) -> String {
        "responses|\(request.endpointID)|\(request.model)"
    }

    func body(for request: GenerationRequest) -> JSON {
        let binding = Self.binding(for: request)
        var input: [JSON] = []
        for message in request.messages {
            switch message {
            case .user(let turn):
                let (text, images) = turn.adapted(toImageSupport: request.supportsImages)
                var parts: [JSON] = text.isEmpty ? [] : [["type": "input_text", "text": text]]
                parts += images.map { ["type": "input_image", "image_url": $0.dataURL] }
                input.append(["role": "user", "content": parts])
            case .assistant(let turn):
                if let replay = turn.replay, replay.binding == binding, let items = replay.value.array {
                    input += items
                } else {
                    if !turn.text.isEmpty { input.append(["role": "assistant", "content": turn.text]) }
                    input += turn.toolCalls.map { call in
                        [
                            "type": "function_call", "call_id": call.id, "name": call.name,
                            "arguments": call.replayableArguments,
                        ]
                    }
                }
            case .toolResult(let result):
                input.append(["type": "function_call_output", "call_id": result.callID, "output": result.content])
            }
        }

        var body: JSON = [
            "model": request.model,
            "instructions": request.system,
            "input": input,
            "store": false,
            "stream": true,
            "include": ["reasoning.encrypted_content"] as JSON,
        ]
        if let effort = request.effort {
            body = body.setting("reasoning", to: [
                "effort": effort.rawValue,
                "summary": request.compatibility.sendsReasoningSummary ? "auto" : nil,
            ] as JSON)
        }
        if !request.tools.isEmpty {
            let tools: [JSON] = request.tools.map { tool in
                [
                    "type": "function", "name": tool.name, "description": tool.description,
                    // Strict mode would require every optional argument to be listed as required.
                    "parameters": tool.parameters, "strict": false,
                ]
            }
            body = body.setting("tools", to: tools)
        }
        return body
    }

    func adjusting(_ request: GenerationRequest, after error: ServiceError) -> GenerationRequest? {
        guard error.rejectsRequest else { return nil }
        var adjusted = request
        // Summaries need a verified organisation on some accounts.
        if request.effort != nil, request.compatibility.sendsReasoningSummary, error.mentions("summary") {
            adjusted.compatibility.sendsReasoningSummary = false
        } else if request.messages.hasReplayData, error.mentions("encrypted", "reasoning item") {
            adjusted.messages = request.messages.removingReplayData()
        } else {
            return nil
        }
        return adjusted
    }

    func makeDecoder(for request: GenerationRequest) -> any ResponseDecoder {
        Decoder(binding: Self.binding(for: request))
    }

    struct Decoder: ResponseDecoder {
        let binding: String
        private var text = ""
        private var reasoning = ""
        private var items: [JSON] = []
        private var completion: JSON = .null
        private var stopReason = ModelResponse.StopReason.finished

        init(binding: String) {
            self.binding = binding
        }

        mutating func decode(_ event: SSEEvent) throws -> [StreamDelta] {
            guard let message = try? JSON(parsing: event.data) else { return [] }
            switch message["type"].string ?? event.name {
            case "response.output_text.delta", "response.refusal.delta":
                guard let part = message["delta"].string else { break }
                text += part
                return [.text(part)]
            case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
                guard let part = message["delta"].string else { break }
                reasoning += part
                return [.reasoning(part)]
            case "response.reasoning_summary_part.added":
                // Summary parts are separate paragraphs without their own line breaks.
                guard !reasoning.isEmpty else { break }
                reasoning += "\n\n"
                return [.reasoning("\n\n")]
            case "response.function_call_arguments.delta":
                return [.toolInput]
            case "response.output_item.done":
                items.append(message["item"])
            case "response.completed":
                completion = message["response"]
            case "response.incomplete":
                completion = message["response"]
                stopReason = completion["incomplete_details"]["reason"].string == "content_filter"
                    ? .refused : .length
            case "response.failed":
                throw ServiceError(streamError: message["response"]["error"])
            case "error":
                throw ServiceError(streamError: message["error"].isNull ? message : message["error"])
            default:
                break
            }
            return []
        }

        func response() -> ModelResponse? {
            guard !completion.isNull else { return nil }
            var response = ModelResponse(text: text, stopReason: stopReason)
            response.inputTokens = completion["usage"]["input_tokens"].int
            response.outputTokens = completion["usage"]["output_tokens"].int

            var output = items.isEmpty ? completion["output"].array ?? [] : items
            output = output.map { item in
                guard item["type"].string == "function_call", (item["call_id"].string ?? "").isEmpty
                else { return item }
                return item.setting("call_id", to: ToolRequest.generatedID())
            }
            response.toolCalls = output.filter { $0["type"].string == "function_call" }.map { item in
                ToolRequest(
                    id: item["call_id"].string ?? "",
                    name: item["name"].string ?? "",
                    arguments: item["arguments"].string ?? ""
                )
            }
            if response.text.isEmpty {
                response.text = output.filter { $0["type"].string == "message" }
                    .flatMap { $0["content"].array ?? [] }
                    .compactMap { $0["text"].string }
                    .joined()
            }
            // Without server-side storage a reasoning item is only usable with its encrypted content.
            let replayable = output.filter {
                $0["type"].string != "reasoning" || $0["encrypted_content"].string != nil
            }
            if !replayable.isEmpty {
                response.replay = ReplayData(binding: binding, value: JSON(replayable))
            }
            return response
        }
    }
}
