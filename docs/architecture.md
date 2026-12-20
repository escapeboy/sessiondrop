# Architecture

```
┌──────────────── Mac ────────────────┐            ┌──────────── agent machine ────────────┐
│ SessionDrop.app (AppKit + SwiftUI)  │            │ sessiondrop (Go, static, stdlib only)  │
│   SessionDropAppKit  UI, drag, menu │  /usr/bin/ │   internal/cc       Claude Code adapter│
│   SessionDropCore    model, ssh,    │──ssh──────►│   internal/store    recv, outbox, gc   │
│                      protocol       │ ControlMaster  internal/deliver tmux / socket      │
│   Sparkle            updates        │            │   internal/watch    JSONL event stream │
│ sessiondropctl (CLI on SessionDropCore)          │   internal/setup    CLAUDE.md block    │
└─────────────────────────────────────┘            └───────────────────────────────────────┘
```

## Principles

1. **No listener.** Everything is an `ssh` command as the user. The helper is not a daemon.
2. **The system `ssh`** and the user's `~/.ssh/config`. Hosts are aliases, not addresses. There is no SSH library.
3. **Upload is separate from delivery.** The file is stored first and its path goes to the Mac clipboard. Delivery is a second step, and when it fails you get a lower level of result, not a lost file.
4. **Never press Enter in someone's terminal.** Paste leaves text in the input line. Only Send can start a turn.
5. **Claude Code internals behind one adapter** (`helper/internal/cc`), with a tested-version list and silent fallback to a lower level.
6. **The helper does not change Claude Code settings.** The only exception is the marked block in `CLAUDE.md`, written by `setup`.
7. **Received files are never opened or executed.**

## Repository

| Path | |
|---|---|
| `helper/` | Go helper. `cmd/sessiondrop`, `internal/{cc,store,deliver,watch,setup,doctor,proto}` |
| `mac/Sources/SessionDropCore` | Foundation only, builds on Linux: model, ssh transport, bootstrap, receiver, view models, replay |
| `mac/Sources/SessionDropAppKit` | the app's UI (macOS 14+) |
| `mac/Sources/SessionDropApp` | `main.swift` |
| `mac/Sources/sessiondropctl` | CLI with the same operations as the app |
| `mac/project.yml` | XcodeGen project for signed release builds (Sparkle via SwiftPM) |
| `mac/Fixtures/recorded/example.jsonl` | a recorded helper stream with example data, used by tests and screenshots |
| `scripts/release/` | release on a Mac: archive, Developer ID, notarization, DMG, Sparkle signature, appcast |
| `docs/adr/`, `docs/design.md`, `docs/findings.md` | design decisions and measured Claude Code behaviour (in Bulgarian) |

## Helper protocol

- Every command prints JSON with `"v": 1`.
- Exit codes: 0 ok, 2 usage, 3 no such session, 4 delivery unavailable, 5 I/O error.

| Command | |
|---|---|
| `version` | helper and protocol version, adapter id |
| `sessions` | live sessions: key, name, cwd, pid, state, tmux target, socket, available levels |
| `recv --session K --name N --size S --sha256 H` | reads the file from stdin and returns its absolute path |
| `deliver --session K --mode auto\|tmux\|socket\|none --action paste\|send [--path P]… --input-json` | text, note and template come as a JSON object on stdin, so they never appear in the process list |
| `send <file>… [--note t]` | for agents: puts files into `~/.sessiondrop/outbox/` |
| `watch` | JSONL stream: `hello`, `sessions` on change, `outbox` on a new file, `ping` every 15 s |
| `fetch <id>` / `ack <id>` | streams an outbox file / marks it received |
| `setup`, `uninstall`, `doctor`, `gc` | |

## Finding sessions

The adapter reads `<config>/sessions/<pid>.json` from every `~/.claude*` directory. It also reads the `CLAUDE_CONFIG_DIR` of running Claude Code processes.

A session counts as live only when:
- the process exists;
- its start time (`/proc/<pid>/stat` field 22 on Linux, `ps -o lstart` on macOS) equals `procStart` in the file;
- the process really is Claude Code.

The session key is derived from the pid, the start time and the pid namespace. A key that matches two sessions is refused.

A tmux target is used only when the pane's tty equals the process's tty.

## Delivery

- **tmux:** `load-buffer` then `paste-buffer -p -d`. Never `send-keys`. Never while the session shows a question (`status: waiting`), because pasted text would be lost there. Image paths are pasted one at a time.
- **socket:** `{"type":"user","message":{"role":"user","content":…},"priority":"next"}` as one line to the session's socket. Sessions without permission prompts hold it. The helper reports `held: yes|expected|no|unknown`.
- Control characters and invisible Unicode (zero-width, bidi and tag characters) are removed from text, notes and paths.

## Updates

- **App:** Sparkle 2. The feed is `appcast.xml` in this repository. Each item points to the notarized DMG of a GitHub release and carries an EdDSA signature.
- **Helper:** the app carries helpers for all platforms in `Contents/Resources/helpers/`. On connect it compares versions and replaces an older helper. The new one is uploaded next to the old, checked for size, SHA-256 and version, then moved into place.

## Releases

Releases are built on a Mac in a logged-in session: `scripts/release/release-via-gui-session.sh <version>`. The steps:

1. Archive the XcodeGen project.
2. Export it with the Developer ID.
3. Check the Team ID, hardened runtime, timestamp, architecture and Sparkle key.
4. Make the DMG, then notarize and staple it.
5. Sign it with `sign_update` and add an item to the appcast.
6. Write `SHA256SUMS` and publish the GitHub release.

CI holds no signing keys. It builds, tests, and checks each published release.
