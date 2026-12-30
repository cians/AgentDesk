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
- A live session reports only on agents it started itself. Those that the history calls running may work
  in another process, so nobody would announce their end. While the conversation is visible,
  `SubagentPanel` has them looked up with `subagentStatuses(_:of:)` until none is left. The badge, the
  panel and the transcript all follow from that. Agents of the live session are left to it.
- `TranscriptItem` has a hand-written flat JSON encoding because the web renderer and the API
  session store depend on it.

## A conversation's life (`AgentDesk/Model`)

`AppModel` keeps every conversation opened during this launch; `Conversation` owns the transcript,
the queue and the live session. `Tests/AgentDeskTests` pins the rules down:

- A session connects with the first message and may be left while it does. Until it exists the
  conversation is *pending*; if it never comes into being, the text returns to the new-session page.
- Messages wait in the queue while a turn runs or the history loads. Text that will not be sent
  after all (stop, failure) goes back to the composer. Nothing the user wrote is ever dropped.
- `steer` gives a message to the running turn instead (⇥, or 引导 on a queued message).
  It enters the transcript when the session reports `.steered`. If the turn ends without it, it is
  sent next, or returned to the composer after a stop or a failure.
- Other front ends may continue a session at any time. `AgentProvider.lastChange` tells when it was
  last written to; `Conversation` compares that when the user returns to the session or to the app,
  and before every message, and rereads the history if somebody else was faster. Nothing is polled, except
  for agents that only the history calls running.
- A provider with `locksOpenSessions` (Codex) keeps others out while a session is live. Idle sessions
  are let go when the app loses the focus. Grants "for this session" end with that.
- *Busy* means a running turn, an open approval or a working background agent. Only idle sessions
  are disconnected (all but the three most recent), reloaded after changes made elsewhere, or moved
  to a new provider instance when the user changes the executable path.
- `Conversation.plan` is the to-do list shown above the composer: the latest since the user's last
  message, until the turn is over with every step done.
- Events count only while their session is the conversation's current one.

## The side panel

`SidePanelLayout` shows either the sub-agents (`SubagentPanel`) or files (`DocumentPanel`), which
cover the former. `DocumentKind` decides how a file is shown: Markdown and source in a web page
(`DocumentController`, `Web/document.html`), HTML without its scripts, PDF with PDFKit, images and
Office documents through Quick Look. The file is read again when it changes. Directories and
everything opened from the new-session page still go to `LinkOpener`.

Images are previewed in the page itself (`Web/images.js`): local image files that a finished answer
mentions or a tool has generated appear as thumbnails below it, and files that do not load are
dropped without a trace. The enlarged view steps through all images of the page; its caption opens
the file in the side panel. Attachments in the composer open in Quick Look.

The app icon is `Resources/AppIcon.icon`; its layer is `Resources/Logo/app-icon.svg` without the
background, which the system draws in its own shape.

## Typography

`Appearance` (fonts, text size, spacing) is part of `library.json`. The web pages receive it as
`TranscriptStyle`, which sets the CSS variables `--sans`, `--mono`, `--px`, `--gap` and
`--line-height`; write new styles in terms of these. The sidebar has fixed type.

## Where data lives

| Data | Owner |
| --- | --- |
| Claude Code, Codex, Antigravity sessions | the client's own store; AgentDesk only reads it |
| Third-party API sessions and endpoints | `~/Library/Application Support/AgentDesk/api/` |
| API keys | login keychain, service `AgentDesk API Keys` |
| Titles, pins, archive flags, last settings, appearance | `~/Library/Application Support/AgentDesk/library.json` |
| Scratch directories of sessions without a project | `~/Library/Application Support/AgentDesk/Workspaces/` |

Because the clients own their sessions, a session started in AgentDesk shows up in the client's own
UI, and the other way round.

## Sidebar grouping

`ProjectResolver` maps a session's directory to a project. Sessions in the clients' own scratch
locations (`~/Documents/Codex/<date>/…`, Claude's `scratch-workspaces`, temp directories, the home
directory) have no project. Sub-directories of a Git repository belong to the repository.
`SidebarContent` also folds sub-directories of a project without Git into that project; directories
that hold repositories (`~/Projects`) do not count as projects around them. A directory that a client
itself keeps as a project (`SessionSummary.isInOwnProject`, so far only Antigravity) stays one in
either case, and takes in the sessions of all clients below it.

The row below the search field narrows the list to one client (`LibraryState.sidebarProvider`; the
provider counts, not the model) and switches to a single list by latest activity
(`sortsSidebarByActivity`, `SidebarContent.recent`). Pinned sessions stay on top either way. Starting
a session with another client clears the filter, so that the new session is visible.

Headless runs (`claude -p` jobs, evaluations in temp directories) are flagged `isAutomated` and
hidden unless the user asks for them.
