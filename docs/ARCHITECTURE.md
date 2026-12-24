# Architecture

```
AgentDesk            SwiftUI app: sidebar, composer, model picker, approvals, settings
├─ SessionLibrary    grouping by project, user overlay (titles, pins, archive), persistence
├─ TranscriptUI      WKWebView transcript (Markdown, diffs, tool calls)
├─ ClaudeProvider    claude -p, stream-json          one process per live session
├─ CodexProvider     codex app-server, JSON-RPC      one shared process
├─ AntigravityProvider  agy acp, JSON-RPC (ACP)      one shared process per app data directory
├─ APIProvider       third-party HTTP APIs, built-in agent loop
├─ ProcessKit        login-shell environment, child processes, JSON-RPC
└─ AgentCore         shared contracts; no I/O
```

## Contracts (`AgentCore`)

`AgentProvider` lists models and sessions, loads history and opens sessions. `AgentSession` is a
live connection: `send` starts a turn, `events` reports everything that happens.

- Exactly one `.turnFinished` follows every successful `send`, including interruption and crashes.
- Sessions never echo the user's own message; the app inserts it when sending.
- `.item` inserts or replaces by ID, `.textDelta` appends. `TranscriptBuffer` implements this.
- Clients may start turns on their own (Claude Code does when a background agent finishes). Those
  begin with `.turnStarted` and end with their own `.turnFinished`.
- Item IDs are the client's own wherever possible, so history and live items line up.
- A tool call lists the sub-agents it started in `ToolCall.subagents`. What they do arrives as
  `.subagent(id:event:)` while the session is live, and from `subagentHistory(_:of:)` afterwards.
  Clicking one in the transcript opens it in the side panel. Their sessions never show up in the
  sidebar, and their approvals are ordinary ones with `subagentID` set.
- `TranscriptItem` has a hand-written flat JSON encoding because the web renderer and the API
  session store depend on it.

## A conversation's life (`AgentDesk/Model`)

`AppModel` keeps every conversation opened during this launch; `Conversation` owns the transcript,
the queue and the live session. `Tests/AgentDeskTests` pins the rules down:

- A session connects with the first message and may be left while it does. Until it exists the
  conversation is *pending*; if it never comes into being, the text returns to the new-session page.
- Messages wait in the queue while a turn runs or the history loads. Text that will not be sent
  after all (stop, failure) goes back to the composer. Nothing the user wrote is ever dropped.
- *Busy* means a running turn, an open approval or a working background agent. Only idle sessions
  are disconnected (all but the three most recent), reloaded after changes made elsewhere, or moved
  to a new provider instance when the user changes the executable path.
- Events count only while their session is the conversation's current one.

## Where data lives

| Data | Owner |
| --- | --- |
| Claude Code, Codex, Antigravity sessions | the client's own store; AgentDesk only reads it |
| Third-party API sessions and endpoints | `~/Library/Application Support/AgentDesk/api/` |
| API keys | login keychain, service `AgentDesk API Keys` |
| Titles, pins, archive flags, last settings | `~/Library/Application Support/AgentDesk/library.json` |
| Scratch directories of sessions without a project | `~/Library/Application Support/AgentDesk/Workspaces/` |

Because the clients own their sessions, a session started in AgentDesk shows up in the client's own
UI, and the other way round.

## Sidebar grouping

`ProjectResolver` maps a session's directory to a project. Sessions in the clients' own scratch
locations (`~/Documents/Codex/<date>/…`, Claude's `scratch-workspaces`, temp directories, the home
directory) have no project. Sub-directories of a Git repository belong to the repository.
`SidebarContent` also folds sub-directories of a project without Git into that project; directories
that hold repositories (`~/Projects`) do not count as projects around them.

Headless runs (`claude -p` jobs, evaluations in temp directories) are flagged `isAutomated` and
hidden unless the user asks for them.
