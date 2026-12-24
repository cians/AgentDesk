# AgentDesk

Native macOS app that puts Claude Code, Codex, Antigravity and user-added third-party LLM APIs
behind one window: pick any model from one menu, browse every client's sessions in one sidebar.

Read `docs/ARCHITECTURE.md` first, and `docs/PROTOCOLS.md` before touching a provider.

## Commands

| Task | Command |
| --- | --- |
| Build everything | `swift build` |
| Unit tests | `swift test` |
| One suite | `swift test --filter ClaudeProviderTests` |
| Build and open the app | `Scripts/build-app.sh --run` |
| Drive a debug build from scripts | `Scripts/adctl DIR launch [--mock]`, then `snapshot`, `click`, `send`, … |
| Tests against the real CLIs | `AGENTDESK_LIVE=1 swift test --filter Live` (consumes the user's quota) |

## Rules

- **The clients own their data.** Never write to `~/.claude`, `~/.codex` or `~/.gemini` directly;
  open their databases read-only. Changes to a session go through the client's own interface.
- **Credentials are off limits.** Never read a client's tokens. Never log environment variables,
  prompts, keys or account identifiers. Third-party API keys live in the Keychain only.
- **A session belongs to one provider for life.** Switching a running session to another client is
  a non-goal; the picker offers other families only for new sessions.
- **No third-party Swift packages.** Vendored JavaScript for the transcript lives in
  `Sources/TranscriptUI/Web/vendor` with its licence and version.
- **UI changes are checked by looking at them.** `adctl` runs the app in the background, out of the
  user's way, with its state in a directory of your choice. `--mock` needs no accounts. Quit the
  instance when you are done.
- **Live tests cost the user money.** Unit tests replay recorded sessions through
  `ScriptedTransport`. Fixtures must not contain personal data.

## Style

- Swift 6 language mode, macOS 26 minimum. Prefer actors; justify every `@unchecked Sendable`.
- Code and comments in English, everything the user reads in Simplified Chinese.
- Comments explain why, not what. Document protocol quirks where the code depends on them.
- Dependencies point downwards only (see the module map in `Package.swift`).
- Client messages are loosely typed: navigate them with `JSON`, ignore what you do not know, and
  never crash on an unexpected shape.
