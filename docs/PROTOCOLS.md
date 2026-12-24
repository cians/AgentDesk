# Client protocols

Observed with Claude Code 2.1.357, Codex 0.180.0 and Antigravity CLI 1.6.3 in December 2026.
Everything here was verified against the real programs; recorded sessions are in
`Tests/*/Fixtures`. In the `.log` fixtures `>>` marks lines sent by AgentDesk and `<<` lines
received from the client.

## Claude Code

One process per session:

```
claude -p --input-format stream-json --output-format stream-json --verbose
       --include-partial-messages --permission-prompt-tool stdio
       --permission-mode <mode> --allow-dangerously-skip-permissions
       [--model <id>] [--effort <level>] (--session-id <uuid> | --resume <id>)
```

- `--session-id` lets us choose the ID of a new session (lower-case UUID).
- `--resume` works from any working directory.
- `--allow-dangerously-skip-permissions` only makes `bypassPermissions` selectable later.
- Set `CLAUDE_CODE_ENTRYPOINT=agentdesk`; it is recorded as `entrypoint` in the history.
- Closing standard input ends the process after the current turn.

### Control requests (AgentDesk → CLI)

`{"type":"control_request","request_id":"…","request":{"subtype":…}}`, answered by
`{"type":"control_response","response":{"subtype":"success"|"error","request_id":"…","response":…|"error":"…"}}`.

| subtype | fields | notes |
| --- | --- | --- |
| `initialize` | | returns `commands`, `models`, `account`, `current_permission_mode`. No model call |
| `set_model` | `model` | |
| `set_permission_mode` | `mode` | `plan`, `default`, `acceptEdits`, `auto`, `bypassPermissions` |
| `apply_flag_settings` | `settings: {effortLevel}` | accepts every level including `max` |
| `interrupt` | | the turn ends with `result` / `error_during_execution` |
| `get_context_usage` | | `categories[]` (`id`, `name`, `tokens`, `kind: used/deferred/buffer/free`), `totalTokens`, `maxTokens` |
| `get_usage` | | `rate_limits.limits[]`: `kind` (`session`, `weekly_all`, …), `group`, `percent` used, `resets_at`, `scope` |

`models[]`: `value`, `resolvedModel`, `displayName`, `description`, `supportedEffortLevels`,
`overflow` (older models). The entry with `value == "default"` duplicates another model.

### Permission prompts (CLI → AgentDesk)

`control_request` / `can_use_tool` with `tool_name`, `input`, `tool_use_id`, `permission_suggestions`.
Reply through `control_response` with
`{"behavior":"allow","updatedInput":<input>,"updatedPermissions":[…]}` or
`{"behavior":"deny","message":"…"}`.

- Suggestions carry a `destination`; rewrite it to `session`, otherwise the grant is written to the
  user's settings files.
- `AskUserQuestion`: allow with `updatedInput = input + {"answers": {"<question text>": "<label>"}}`.
- `ExitPlanMode`: `input.plan` is Markdown. Allowing it leaves plan mode.
- `control_cancel_request` with a `request_id` withdraws a prompt.

### Output stream

- `system`/`init`, `system`/`status` (`permissionMode` changes), `system`/`compact_boundary`.
- `stream_event` wraps raw Anthropic streaming events. `assistant` repeats each finished content
  block in its own message (same `message.id`, one block per message, in block order).
- `user` messages carry `tool_result` blocks plus a structured `tool_use_result`
  (`structuredPatch` for edits, `stdout`/`stderr` for Bash).
- Messages with a non-null `parent_tool_use_id` belong to a sub-agent.
- `result` ends the turn: `subtype`, `is_error`, `result`, `errors`, `api_error_status`,
  `duration_ms`, `modelUsage[*].contextWindow`.

### History

`~/.claude/projects/<encoded-start-directory>/<session-id>.jsonl`, append-only, up to hundreds of
MB. Sub-agent transcripts live in sub-directories and are not sessions.

- Useful types: `user`, `assistant`, `system`; `custom-title.customTitle`, `ai-title.aiTitle`
  (re-appended regularly, so the tail of the file has them), `last-prompt.lastPrompt`,
  `relocated.relocatedCwd`. Everything else is bookkeeping.
- `cwd` follows the agent's `cd`; the session's directory is `relocatedCwd` or else the first `cwd`.
- `entrypoint`: `cli`, `claude-desktop`, `claude-desktop-3p`, `t3-code`, `agentdesk`; the `sdk-*`
  values are headless jobs.
- Skip `isSidechain`, `isMeta` and `isCompactSummary` records. User records whose text starts with a
  tag such as `<task-notification>`, `<system-reminder>` or `<local-command-stdout>` are not typed
  by the user.
- Rewinding leaves abandoned branches in the file: when several typed prompts share a `parentUuid`,
  only the last one and its descendants are current.

## Codex

One `codex app-server` process serves all threads. JSON-RPC 2.0, one message per line; the server
omits the `jsonrpc` field. The full schema can be generated with
`codex app-server generate-ts --out <dir>`.

1. `initialize` `{clientInfo:{name,title,version}, capabilities:{experimentalApi:true}}`, then the
   `initialized` notification.
2. `model/list` → `data[]` with `id`, `displayName`, `description`, `hidden`, `isDefault`,
   `supportedReasoningEfforts[].reasoningEffort`, `defaultReasoningEffort`, `inputModalities`.
3. `thread/list` `{limit, cursor, modelProviders:[], sortKey:"updated_at"}` → `data[]`, `nextCursor`.
   An empty `modelProviders` means all providers. Only interactive sources are returned by default.
   Timestamps are Unix seconds.
4. `thread/read` `{threadId, includeTurns:true}` → `thread.turns[].items[]`.
5. `thread/start` `{cwd, model, approvalPolicy, sandbox}` / `thread/resume` `{threadId, excludeTurns:true}`.
6. `turn/start` `{threadId, input, model, effort, approvalPolicy, approvalsReviewer, sandboxPolicy}`.
   Overrides stick for later turns. `turn/interrupt` `{threadId, turnId}`.

Notifications carry `threadId`. `item/started` and `item/completed` share the item ID;
`item/agentMessage/delta`, `item/reasoning/summaryTextDelta` and
`item/commandExecution/outputDelta` append. `turn/completed` ends the turn with
`turn.status` `completed`, `interrupted` or `failed` (`turn.error.message`, `.codexErrorInfo`, e.g.
`usageLimitExceeded`). `turn/plan/updated` is the to-do list. `thread/tokenUsage/updated` has
`tokenUsage.last.totalTokens` and `modelContextWindow`.

Server requests: `item/commandExecution/requestApproval`, `item/fileChange/requestApproval` →
`{"decision":"accept"|"acceptForSession"|"decline"|"cancel"}`; `item/tool/requestUserInput` →
`{"answers":{"<id>":{"answers":["…"]}}}`. `serverRequest/resolved` withdraws a request. Request IDs
are numbers starting at 0.

Quirks: commands arrive wrapped in `/bin/zsh -lc "…"`, the readable form is in `commandActions[]`.
`fileChange.changes[].diff` is raw file content for `add`/`delete` and unified hunks for `update`.

`account/rateLimits/read` → `rateLimits.primary` / `.secondary` with `usedPercent`,
`windowDurationMins`, `resetsAt` (Unix seconds).

Rollout files (`thread.path`, JSONL) contain `event_msg` records with `payload.type ==
"token_count"` and `payload.info.last_token_usage` / `.model_context_window`.

## Antigravity

`agy acp` speaks the Agent Client Protocol (JSON-RPC 2.0, one message per line) and serves many
sessions. The CLI and the desktop app keep separate stores; a server only opens sessions of its own
store: `antigravity-cli` (default) or `antigravity` (`agy acp --app-data-dir antigravity`).

1. `initialize` `{protocolVersion:1, clientCapabilities:{fs:{readTextFile:false,writeTextFile:false},terminal:false}, clientInfo}`.
2. `session/new` `{cwd, mcpServers:[]}` → `sessionId`, `configOptions`, `modes`. Creates a (empty)
   conversation on disk immediately, so never call it just to probe.
3. `session/load` `{sessionId, cwd, mcpServers:[]}` replays the history as `session/update`
   notifications before it answers. `session/resume` continues without replay. Neither changes the
   stored conversation. `session/close` releases it.
4. `session/set_config_option` `{sessionId, configId, value}` with `configId` `model`,
   `thought_level` or `mode` (`default`, `accept-edits`, `auto`, `plan`).
5. `session/prompt` `{sessionId, prompt:[{type:"text",text}|{type:"image",data,mimeType}]}`. The
   *response* ends the turn: `stopReason` `end_turn`, `cancelled`, `refusal`, `max_tokens`, ….
   Use `JSONRPCPeer.submit` so it stays ordered behind the last chunk.
6. `session/cancel` is a notification.

`session/update` kinds: `agent_message_chunk` / `agent_thought_chunk` (`messageId` groups chunks),
`user_message_chunk` (replay only), `tool_call`, `tool_call_update`, `plan`, `usage_update` (`used`,
`size`), `session_info_update` (`title`), `available_commands_update`, `config_option_update`.

`session/request_permission` offers `options[]` with `kind` `allow_once`, `allow_always`,
`reject_once`; reply `{"outcome":{"outcome":"selected","optionId":…}}` or
`{"outcome":{"outcome":"cancelled"}}`. Request IDs are strings.

`session/list` takes minutes with thousands of conversations. Read
`~/.gemini/<store>/conversation_summaries.db` (SQLite, WAL) read-only instead: table
`conversation_summaries` with `conversation_id`, `title` (often empty), `preview`, `step_count`,
`last_modified_time` (text, UTC), `workspace_uris` (JSON array of `file://` URIs), `app_data_dir`,
`killed`, `parent_conversation_id`, and in newer stores `non_top_level`. Each store's database may
also list the other store's conversations.

`agy models` prints `<id>\t<Name (Level)>` per line; variants differ only in the effort suffix.
`agy usage --json` → `command.data.groups[]` with `name` and `buckets[]` (`window` `weekly`/`5h`,
`remaining_fraction`, `reset_time`).
