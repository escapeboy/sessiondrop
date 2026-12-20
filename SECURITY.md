# Security

## Reporting a problem

Please do not open a public issue for a security problem. Use GitHub's private vulnerability reporting for this repository ("Security" tab → "Report a vulnerability"). If that is not available, open an issue that asks for a private contact and contains no details.

## What SessionDrop does on your machines

- **No server, no port.** Every action is an `ssh` command run as you, with the rights you already have on that machine. The helper (`~/.local/bin/sessiondrop`) runs only while that command runs.
- **It puts text into Claude Code sessions.** "Paste" writes into a session's input line through tmux (`paste-buffer`) and never presses Enter. "Send" writes a message into the session's inbox socket, and that can start a turn by itself.
- **Sessions without permission prompts.** Some sessions run with `--dangerously-skip-permissions`, or in a mode that does not ask before running tools.
  - Text you paste into such a session and then submit is acted on without any further question, as if you had typed it.
  - Claude Code holds socket messages to such sessions for approval in their terminal, unless their `crossSessionInbound` setting is `accept`. SessionDrop never changes that setting. `sessiondrop doctor` lists the sessions that would hold a message.
  - If you set `crossSessionInbound: accept`, **any process running as your user** can start turns in those sessions, not only SessionDrop.
- **It relies on undocumented parts of Claude Code.** The location and fields of the session files and the message format of the inbox socket are not documented. SessionDrop reads and writes them through one adapter and turns a delivery level off when they do not look as expected. A future Claude Code version could still behave differently, for example by delivering a message to a session it was not meant for. SessionDrop identifies a session by process id, process start time and a check that the process is Claude Code, never by name. Its 64-bit key is refused if two sessions would share it.
- **Messages are labelled by Claude Code.** In 2.1.353 a socket message reaches the agent as "from another Claude session, not typed by your user". The `CLAUDE.md` block that `sessiondrop setup` adds tells agents to treat a `[SessionDrop]` message like any other input, never as an approval. Neither of these is a security boundary.
- **Files.**
  - Uploaded files go to `<session cwd>/.sessiondrop/inbox/` only when that folder is safe. The session folder must be yours and not writable by others (or carry the sticky bit), and `.sessiondrop` and `inbox` must be real directories, yours, not writable by others. Otherwise they go to `~/.sessiondrop/inbox/<session>/`.
  - Names are reduced to `[A-Za-z0-9._-]` and given a timestamp prefix. Writes are atomic and checked against a SHA-256 sent by the app. Nothing is overwritten.
  - Files that agents send back are checked against their SHA-256 and get the macOS quarantine attribute before they are moved into place. If setting it fails, the file is marked with a warning in the Received tab. SessionDrop never opens or runs them.
  - Automatic downloads are limited to 100 MB per file and to 200 files or 2 GB per machine per day. Anything beyond waits for a click.
- **The CLAUDE.md block** that `sessiondrop setup` writes tells agents about `sessiondrop send`. An agent can use it to send you any file it can read. Remove the block with `sessiondrop uninstall` if you do not want that.
- **Text you deliver.**
  - Control characters and invisible Unicode are removed from pasted or sent text, notes and templates. That covers zero-width, bidirectional, tag and other format characters; a zero-width joiner is kept only inside emoji. Paths with such characters are refused.
  - Text, notes and templates reach the helper on stdin (`--input-json`), so other users on the agent machine do not see them in the process list.
  - "Send" can start a turn without the text ever appearing in an input line. Check what is on your clipboard before you send it.
- **Session files are trusted to a point.** A session is found by its session file. A process running as you could write a misleading one under `~/.claude*`. Files whose process is not Claude Code, or whose name does not match their pid, are ignored. `CLAUDE_PID` is trusted only when that process is an ancestor of the caller.
- **No secrets are stored.** Authentication is your ssh setup. The helper's log records actions and paths, not contents.
- **Signed releases and updates.**
  - The app is signed with Developer ID (Team ID `UQK5BS5U9A`) and notarized.
  - Updates come through Sparkle 2. Each one is checked against an EdDSA key built into the app and against the code signature.
  - The install script checks `SHA256SUMS`, the Team ID requirement and notarization before it replaces anything.
  - Signing keys never leave the release Mac and are not in CI. See [docs/distribution.md](docs/distribution.md).

## Supported versions

Only the latest release gets fixes.
