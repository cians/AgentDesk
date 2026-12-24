import AgentCore
import Foundation

/// Assembles a transcript from the updates that `session/load` replays.
struct HistoryBuilder {
    private var buffer = TranscriptBuffer()
    private var mapper: UpdateMapper
    private var turn = 0
    private var isTurnOpen = false
    /// The message that further `user_message_chunk`s add to.
    private var openPrompt: (id: String, message: UserMessage)?
    private(set) var firstPrompt: String?

    init(conversationID: String) {
        mapper = UpdateMapper(namespace: "history", conversationID: conversationID, isLive: false)
    }

    var subagentCalls: [SubagentCall] { mapper.subagentCalls }

    mutating func apply(_ update: JSON) {
        guard update["sessionUpdate"].string == "user_message_chunk" else {
            for event in mapper.apply(update) {
                buffer.apply(event)
                isTurnOpen = true
                openPrompt = nil
            }
            return
        }

        let content = update["content"]
        var text = ""
        var attachment: Attachment?
        switch content["type"].string {
        case "image":
            if let data = content["data"].string, let mimeType = content["mimeType"].string {
                attachment = Attachment(
                    id: "image-\(turn)-\(openPrompt?.message.attachments.count ?? 0)",
                    kind: .image, name: "图片", dataURL: "data:\(mimeType);base64,\(data)"
                )
            }
        case "resource_link":
            if let uri = content["uri"].string {
                attachment = Attachment(
                    id: uri, kind: .file, name: content["name"].string ?? uri,
                    path: URL(string: uri).flatMap { $0.isFileURL ? $0.path(percentEncoded: false) : nil }
                )
            }
        default:
            text = content["text"].string?.removingPromptWrappers ?? ""
        }
        guard !text.isEmpty || attachment != nil else { return }

        if openPrompt == nil {
            closeTurn()
            turn += 1
            mapper.beginTurn()
            isTurnOpen = true
            openPrompt = ("user-\(turn)", UserMessage(text: ""))
        }
        guard var prompt = openPrompt else { return }
        if !text.isEmpty {
            prompt.message.text += prompt.message.text.isEmpty ? text : "\n\(text)"
        }
        if let attachment { prompt.message.attachments.append(attachment) }
        openPrompt = prompt
        if turn == 1 { firstPrompt = prompt.message.text }
        buffer.upsert(TranscriptItem(id: prompt.id, content: .user(prompt.message)))
    }

    /// - Parameters:
    ///   - subagents: States of the sub-agents that the index lists, by tool call ID.
    ///   - isRunning: The conversation is still being worked on, so its last turn stays open.
    mutating func finish(
        subagents: [String: ToolCall.Status] = [:], isRunning: Bool = false
    ) -> [TranscriptItem] {
        for event in mapper.updateSubagents(subagents) { buffer.apply(event) }
        if isRunning {
            // The replay only has whole messages, even while the agent goes on working.
            for event in mapper.finishMessage() { buffer.apply(event) }
        } else {
            closeTurn()
        }
        return buffer.items
    }

    private mutating func closeTurn() {
        guard isTurnOpen else { return }
        isTurnOpen = false
        for event in mapper.endTurn(.completed) { buffer.apply(event) }
        // The replay carries no timing.
        buffer.upsert(TranscriptItem(id: "turn-end-\(turn)", content: .turnEnd(TurnSummary(status: .completed))))
    }
}
