import AgentCore
import Foundation

/// What `subagents/agent-<id>.meta.json` records about one sub-agent, and where its transcript is.
struct SubagentFile: Sendable {
    var transcript: URL
    var toolUseID: String?
    var model: String?
    var isFinished = false
}

extension SessionStore {
    /// The sub-agents of a session, including nested ones, keyed by the `tool_use` ID that started them.
    nonisolated func subagents(of sessionID: String) -> [String: SubagentFile] {
        var files: [String: SubagentFile] = [:]
        for directory in subagentDirectories(of: sessionID) {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            )) ?? []
            for url in contents where url.lastPathComponent.hasSuffix(".meta.json") {
                guard let data = try? Data(contentsOf: url), let meta = try? JSON(parsing: data),
                      let toolUseID = meta["toolUseId"].string
                else { continue }
                files[toolUseID] = SubagentFile(
                    transcript: url.deletingPathExtension().deletingPathExtension().appendingPathExtension("jsonl"),
                    toolUseID: toolUseID,
                    model: meta["model"].string,
                    isFinished: meta["finished"].bool == true
                )
            }
        }
        return files
    }

    /// Finds a sub-agent without a `meta.json` through the result of the call that started it.
    nonisolated func unlistedSubagent(_ toolUseID: String, of sessionID: String) -> SubagentFile? {
        let directories = subagentDirectories(of: sessionID)
        // The caller of a nested agent is itself a sub-agent.
        let callers = [file(of: sessionID)].compactMap(\.self) + directories.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }.filter { $0.pathExtension == "jsonl" }

        for caller in callers {
            guard let data = try? Data(contentsOf: caller, options: .alwaysMapped),
                  data.containsBytes(of: toolUseID)
            else { continue }
            for line in data.jsonLines where line.containsBytes(of: toolUseID) && line.containsBytes(#""agentId""#) {
                guard let record = try? JSON(parsing: line),
                      ToolResult.all(in: record).contains(where: { $0.id == toolUseID }),
                      let agentID = record["toolUseResult"]["agentId"].string
                else { continue }
                return directories
                    .map { $0.appending(path: "agent-\(agentID).jsonl") }
                    .first { FileManager.default.fileExists(atPath: $0.path) }
                    .map { SubagentFile(transcript: $0, toolUseID: toolUseID) }
            }
        }
        return nil
    }

    /// Next to the session file, in every project the session has been in.
    private nonisolated func subagentDirectories(of sessionID: String) -> [URL] {
        projectDirectories().map {
            $0.appending(path: "\(sessionID)/subagents", directoryHint: .isDirectory)
        }
    }
}
