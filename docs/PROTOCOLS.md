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
- `--replay-user-messages` echoes our messages with the `uuid` we gave them. A message sent while the
  CLI runs a turn of its own can be folded into that turn, whose only `result` then has the origin
  `task-notification`; the echo tells which turn took the message.
- A message sent during any turn goes into the CLI's queue. The turn takes it in with its next request
  to the model; if there is none, it starts the next turn. The echo comes when it is taken in, and
  `result.user_message_uuids` lists the messages a turn answered. `cancel_async_message`
  `{message_uuid}` withdraws a queued one; without that, it still runs after an `interrupt`.
  (Read from the CLI's own descriptions in 2.1.358 and from stored sessions, not recorded live.)
- `--allow-dangerously-skip-permissions` only makes `bypassPermissions` selectable later.
- Models after Opus 4.7, Sonnet 4.6 and Haiku 4.5 get no to-do list by default.
  `CLAUDE_CODE_ENABLE_TODO_TOOLS=1` turns it on; with `CLAUDE_CODE_ENABLE_TASKS=0` it is `TodoWrite`,
  which sends the whole list each time, instead of `TaskCreate`/`TaskUpdate`, which send changes.
  Claude Desktop brings a planning tool of its own (`mcp__ccd_turn__update_plan`).
- Set `CLAUDE_CODE_ENTRYPOINT=agentdesk`; it is recorded as `entrypoint` in the history.
- Closing standard input ends the process after the current turn.

- `--mcp-config <JSON>` adds MCP servers for this process only and expands `${VARIABLES}` in headers, which
  keeps the token out of the arguments. `--allowedTools mcp__<server>` allows all tools of a server. Both
  options take any number of values and need another option behind them. Before `initialize` the CLI sends
  `server/discover`; "method not found" is a fine answer.
- A tool call to an MCP server is given up after some minutes without a response or progress notification
  unless the server has a `timeout` (ms, a hard limit). (Read from the CLI's messages, not tried.)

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
- Messages with a non-null `parent_tool_use_id` belong to a sub-agent, see below.
- `result` ends the turn: `subtype`, `is_error`, `result`, `errors`, `api_error_status`,
  `duration_ms`, `modelUsage[*].contextWindow`.

### Sub-agents

Started by the `Agent` tool (`Task` in old sessions): `input.description`, `.prompt`,
`.subagent_type`, `.run_in_background`. AgentDesk uses the `tool_use` ID as `Subagent.id`.

- With `--forward-subagent-text` the sub-agent's `user` and `assistant` messages arrive as whole
  blocks (never as `stream_event`) with `parent_tool_use_id` set to that ID. Without the flag its
  text and thinking are missing. Its prompt arrives first, as a `user` message.
- `system`/`task_started` (`task_id`, `tool_use_id`, `description`, `subagent_type`,
  `is_backgrounded`, `task_type`: `local_agent`, but also `local_bash`), `task_progress`,
  `task_updated` (`patch.status`) and `task_notification` (`status`) report its state. Shell
  commands use the same messages; `owned_by_subagent` marks those of a sub-agent.
- **Background agents outlive the turn.** The tool result arrives at once ("Async agent
  launched…"), `result` ends the turn, and sub-agent messages keep arriving. When the agent is done,
  the CLI starts a turn of its own: `system`/`init` … `result` without any input from us.
- The prompt of a background agent is only in `task_started` (`prompt`); no `user` message repeats it.
- Permission prompts of a sub-agent are ordinary `can_use_tool` requests with an `agent_id`.
- History: `<project>/<session-id>/subagents/agent-<agent-id>.jsonl`, same record format, every
  record has `isSidechain: true`. `agent-<agent-id>.meta.json` holds `toolUseId`, `agentType`,
  `description`, `model`, `finished`. In the parent, `toolUseResult.agentId` names the agent, and a
  user record starting with `<task-notification>` reports the end of a background agent. When the
  agent finishes during a turn, that text is in an `attachment` record of type `queued_command`
  instead.

### History

`~/.claude/projects/<encoded-start-directory>/<session-id>.jsonl`, append-only, up to hundreds of
MB. Sub-directories hold sub-agent transcripts and other files; they are not sessions.

- Useful types: `user`, `assistant`, `system`; `custom-title.customTitle`, `ai-title.aiTitle`
  (re-appended regularly, so the tail of the file has them), `last-prompt.lastPrompt`,
  `relocated.relocatedCwd`. Everything else is bookkeeping.
- `cwd` follows the agent's `cd`; the session's directory is `relocatedCwd` or else the first `cwd`.
- `entrypoint`: `cli`, `claude-desktop`, `claude-desktop-3p`, `t3-code`, `agentdesk`; the `sdk-*`
  values are headless jobs.
- Skip `isSidechain`, `isMeta` and `isCompactSummary` records. User records whose text starts with a
  tag such as `<task-notification>`, `<system-reminder>` or `<local-command-stdout>` are not typed
  by the user.
- The output of a slash command is stored under the outer `uuid` of the live message, not under its
  `message.id`.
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
   `turn/steer` `{threadId, expectedTurnId, input}` adds input to the running turn and fails when
   that turn is not the active one.

**One writer per thread.** A process that has a thread loaded holds a lock on it; `thread/resume` in
any other process fails with "already has an active writer". `thread/read` always works and reads the
current state from disk. `thread/unsubscribe` alone keeps the lock for a long time; with
`-c thread_unload_delay_secs=0` the thread closes within half a second. Until then `thread/resume`
answers "is closing; retry".

`config` of `thread/start` and `thread/resume` overrides `config.toml` for one thread. With the key
`mcp_servers.<name>` it adds an MCP server: `url`, `http_headers`, `tool_timeout_sec`,
`default_tools_approval_mode` (`auto`, `prompt`, `writes`, `approve`). `mcpServer/tool/call`
`{threadId, server, tool, arguments}` calls a tool without a model, which is handy for trying things.
A thread in a scratch `CODEX_HOME` needs no account for this.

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

Sub-agents are threads of their own (`thread.source.subAgent.thread_spawn` with
`parent_thread_id`, `agent_nickname`, `agent_role`) and are read with `thread/read` like any other;
their thread ID is `Subagent.id`. `thread/list` leaves their `parentThreadId` empty, `thread/read`
fills it. The parent refers to them in two kinds of items:
`collabAgentToolCall` (`tool` `spawnAgent`, `sendInput`, `wait`, `resumeAgent`, `closeAgent`, …;
`receiverThreadIds`, `prompt`, `model`, `agentsStates[<thread>].status`) and, in other versions,
`subAgentActivity` (`kind`, `agentThreadId`, `agentPath`). Notifications of a running sub-agent
arrive on the same connection under its own `threadId`.

Rollout files (`thread.path`, JSONL) contain `event_msg` records with `payload.type ==
"token_count"` and `payload.info.last_token_usage` / `.model_context_window`. Codex compresses old rollouts to
`.jsonl.zst` although `thread.path` still names the `.jsonl`; there is no context usage for those.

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

Sub-agents are started by the `invoke_subagent` tool (`args.Prompt`, `.Role`, `.TypeName`) and are
conversations of their own, linked by `parent_conversation_id` in the index described next. The tool
call does not name the conversation; match `Role` against field 17.8.2 of the protobuf in
`raw_summary`, and the order of calls against the creation time in field 17.2. `session/load` works on
sub-conversations (their replay lacks the prompt).

- `agy` keeps a prompt open until its background agents have reported back; what the model says about
  the report belongs to the same turn. Its changelog also mentions turns without a prompt. We have
  not seen one; if it comes, nothing announces its end, so the session asks the index.
- A sub-agent's call that needs permission arrives in the parent's session with the ID
  `<sub-conversation>:<call>`. Nothing else about a sub-agent is announced: read `status` and
  `not_fully_idle` in the index, and `session/load` the sub-conversation for its transcript.
- `session/close` on a sub-conversation that is still working stops the agent.
- The index does not record that an agent was interrupted, so history shows it as completed.
- An agent may go on in an older process after its parent was loaded by a new one. Its end changes its own
  row only, not the `last_modified_time` of the parent, and `session/resume` does not mention it (seen with
  1.6.5). `killed` outranks `status`: `agy`'s own index of active conversations (`…_exempt_recency`)
  leaves killed ones out even when `status` still says running.

**No locks, no rereading.** A process keeps every conversation it has loaded in memory, also after
`session/close`, and never notices what another process adds. If it then takes a prompt, it writes its
own version of the steps and the other process's turns are lost. AgentDesk therefore starts a new
process for a conversation whose `last_modified_time` has changed (`ACPServer`). The same holds for
other `agy` processes that still have a conversation in memory after AgentDesk has continued it;
nothing can be done about that from here. (`--process-per-session` also avoids stale copies, but puts
sub-conversations into processes of their own.) Loading does not change `last_modified_time`; a turn
does within about five seconds.

**Prompts during a turn** join it (recorded with 1.6.4). The previous `session/prompt` is answered at once
with `end_turn`, although its work goes on; the response to the new one ends the turn. Running tools
are not disturbed. The model sees the message with its next step, which is also where the history has
it; text that is being written is finished first. `session/cancel` ends the whole turn, and a
message that no step has followed by then is missing from the history.

`mcpServers` entries for HTTP are `{type:"http", name, url, headers:[{name, value}]}`; the server
announces `mcpCapabilities.http`. AgentDesk's own server is passed this way according to the protocol, but
that has not been tried with the real program, as `session/new` needs an account and leaves a conversation.

Further quirks: calls to MCP servers have the kind `execute`. The to-do list is a tool call,
`update_steps`. `ask_question` puts its question into the chat and reports itself as failed. After
`session/resume` there is no `usage_update` before the next request; `session/load` sends one.

`session/list` takes minutes with thousands of conversations. Read
`~/.gemini/<store>/conversation_summaries.db` (SQLite, WAL) read-only instead: table
`conversation_summaries` with `conversation_id`, `title` (often empty), `preview`, `step_count`,
`last_modified_time` (text, UTC), `workspace_uris` (JSON array of `file://` URIs), `app_data_dir`,
`killed`, `parent_conversation_id`, `project_id`, and in newer stores `non_top_level`. `project_id` is
a UUID for projects the user created and otherwise `default-cli-project` or `outside-of-project`. Each store's database may
also list the other store's conversations.

`agy models` prints `<id>\t<Name (Level)>` per line; variants differ only in the effort suffix.
`agy usage --json` → `command.data.groups[]` with `name` and `buckets[]` (`window` `weekly`/`5h`,
`remaining_fraction`, `reset_time`).
