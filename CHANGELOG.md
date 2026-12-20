# Changelog

## Unreleased

- `sessiondrop doctor` warns only about old Podai outbox items that were never received, the ones `sessiondrop setup` moves. Received items no longer count as leftovers.

## 0.2.1

- **Fix: machines could not connect** ("unix_listener: path ... too long for Unix domain socket").
  - The ssh ControlMaster socket path under `~/Library/Caches/SessionDrop/cm` was too long for macOS with a user name of 8 letters or more.
  - The socket name is now a 16-character hash. If the path is still too long, the app connects without connection sharing.

## 0.2.0

First public release under the new name.

- **Renamed from Podai to SessionDrop.**
  - App `SessionDrop.app` (bundle id `net.fleetq.sessiondrop`), helper `sessiondrop`, CLI `sessiondropctl`.
  - Agent-side state moves to `~/.sessiondrop`, and the message prefix is now `[SessionDrop]`.
  - Settings, received history and the login item are migrated on first start. `sessiondrop setup` replaces the old CLAUDE.md block and moves waiting outbox files.
- **Signed, notarized releases with automatic updates** (Sparkle 2, EdDSA-signed appcast).
  - "Check for Updates…" is in the app menu; the automatic check can be turned off in Settings.
  - Install with Homebrew (`brew install --cask escapeboy/tap/sessiondrop`) or with the install script, which no longer needs `gh`.
- **Security:**
  - 64-bit session keys; an ambiguous key is refused; a session counts only when its process is Claude Code.
  - Invisible Unicode is stripped from pasted text.
  - Text, notes and templates reach the helper on stdin, not in the process list.
  - Uploads go to an inbox only if it is safe: owned by you, not writable by others, no symlinks.
  - Received files are quarantined before they appear, with a daily limit on automatic downloads.
  - The CLAUDE.md block no longer gives `[SessionDrop]` messages any authority.
  - `CLAUDE_PID` and `CLAUDE_CODE_MESSAGING_SOCKET` are trusted only when they name an ancestor process.
  - The install script checks the Team ID and notarization.
- "Copy diagnostics" in Settings copies versions, settings and machine states for a bug report.
- Pre-release helper versions compare numerically (`rc2` is older than `rc10`).
- No default machine. On first start, Settings open with what a machine needs.
- English and Bulgarian interface, following the macOS language. The CLAUDE.md block and the messages follow the machine's locale.
- Claude Code 2.1.353 is a tested version.
- `sessiondropctl` requires `--host`.

## 0.1.2 — 2026-12-19

- ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z and ⇧⌘Z work in Settings and in the search field. The app had no main menu, so AppKit did not route these keys.
- A popover opened by a drag closes 1.5 s after a drop that reached the session. It stays open for "only the clipboard", held messages and errors.

## 0.1.1 — 2026-12-19

- Settings window has content and can be resized.
- The popover opens while a drag approaches the menu-bar icon, before Mission Control. Clicks in other apps no longer close it.
- ⌥ held from the global hotkey no longer turns a drop into "Send".

## 0.1.0 — 2026-12-19

- First release: menu-bar app, Go helper for Linux amd64/arm64 and macOS arm64, "Paste" via tmux, "Send" via the inbox socket, files back from agents with `sessiondrop send`.
