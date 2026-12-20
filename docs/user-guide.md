# SessionDrop user guide

## Contents

- [How it works](#how-it-works)
- [Machines](#machines)
- [The popover](#the-popover)
- [Delivery levels](#delivery-levels)
- [Received files](#received-files)
- [Settings](#settings)
- [On the agent machine](#on-the-agent-machine)
- [Migrating from Podai](#migrating-from-podai)
- [Troubleshooting](#troubleshooting)
- [Compatibility](#compatibility)

## How it works

```
SessionDrop.app ──/usr/bin/ssh (ControlMaster)──► sessiondrop helper on the agent machine
                                                   ├─ sessions   finds live Claude Code sessions
                                                   ├─ recv       stores an upload in the session's folder
                                                   ├─ deliver    tmux paste / inbox-socket message
                                                   └─ send/watch/fetch/ack   files from agents to you
```

1. The app keeps one ssh control connection per machine and runs `sessiondrop watch` over it. `watch` streams the session list and new files from agents.
2. When you drop something, the app uploads it with `sessiondrop recv`. The upload is checked with SHA-256 and written atomically.
3. The remote path goes to your clipboard.
4. The app then calls `sessiondrop deliver`.

The helper only runs while one of these ssh commands runs. It never listens on a port.

## Machines

A machine is an alias from your Mac's `~/.ssh/config`:

```
Host devbox
  HostName devbox.example.net
  User dev
  IdentityFile ~/.ssh/id_ed25519
```

It must log in without asking for a password. Use a key, ssh-agent or a hardware key. Test with `ssh devbox true`.

**Add a machine:** Settings → Machines → type the alias → Add. The app connects and checks `sessiondrop version`.

- **No helper, or an older one:** the app uploads the helper it carries (Linux x86-64/arm64, macOS arm64) to `~/.local/bin/sessiondrop`. It checks the size, SHA-256 and version before it replaces anything.
- **After the first install:** the app asks once whether to run `sessiondrop setup`. You can run it later with "Run sessiondrop setup".

**Status words in Settings:** Connected · Connecting… · No helper · Helper is old · No connection.

If a connection drops, the app retries after 1, 2, 4 … up to 30 seconds. The list shows the last known sessions with their age.

## The popover

Open it with a click on the icon, with the hotkey (⌃⌥⌘V by default), or by dragging something towards the icon.

- Sessions are grouped by machine. Recently used ones come first. Background sessions (`claude -p`, SDK agents) are folded under "Background (N)".
- Each row shows the name, project, folder, state (idle, busy, waiting for an answer) and the delivery level you will get.
- Each row has two buttons: **Paste** (the main one) and **Send**. Send can take a note.

| Key | Action |
|---|---|
| typing | filters the list |
| ↑ ↓ | moves the selection |
| Enter / ⌥Enter | Paste / Send in the selected row |
| ⌘1 … ⌘9 | Paste in that row; ⌥⌘1 … ⌥⌘9 sends |
| Esc | clears the search, then closes |
| ⌘, | Settings |
| ⌘A ⌘C ⌘V ⌘X ⌘Z | text editing in the search and note fields; ⌘V in the search pastes text into the search, it does not deliver |

**Dragging:**

- Drop on a row: delivered with the default action. Hold ⌥ while dropping to use the other one.
- Drop on the icon: the content waits at the top of the popover until you choose a session.
- A popover opened by a drag closes 1.5 s after a successful delivery. It stays open on errors, so you can read them.

## Delivery levels

| Level | How | When |
|---|---|---|
| Into the input line | tmux `paste-buffer -p` (bracketed paste) into the session's pane, no Enter | "Paste", when the session runs in tmux and no question or menu is open |
| As a message | one JSON line into the session's inbox socket | "Send", or "Paste" when there is no tmux pane |
| Clipboard only | nothing is sent | when neither is possible; the path is on your clipboard |

What is sent:

- **Files:** their paths on the remote machine.
- **Images:** the clipboard image is saved as PNG and sent as a file. Claude Code shows a pasted image path as `[Image #N]`.
- **Text:** as it is. Longer than 4,000 characters, it is saved as a `.md` file and sent as a file.

**Sessions that skip permission prompts.** A session started with `--dangerously-skip-permissions`, or in a mode that does not ask, holds messages from other processes until you approve them in its terminal. The row says so ("may wait for approval"), and the result says "Sent, waiting for approval". The exception is a session whose `crossSessionInbound` setting is `accept`. SessionDrop never changes that setting. See [SECURITY.md](../SECURITY.md).

**Messages are labelled.** Claude Code tells the agent that a socket message came "from another Claude session". Agents treat it as information and may refuse to act on instructions in it. To ask the agent to do something, use Paste and press Enter yourself.

## Received files

An agent sends you a file with:

```sh
sessiondrop send build/report.pdf --note "test results"
```

- **While the app is connected:** files up to 100 MB are downloaded automatically, within a daily limit of 200 files or 2 GB per machine. Larger files, and anything over the limit, wait for a click in the "Received" tab.
- **While it is not connected:** files wait on the machine for 30 days, and are fetched on the next connection.
- Files land in `~/Downloads/SessionDrop/<machine>/<session>/`. You can change the folder in Settings.
- Every file is checked against its SHA-256 and gets the macOS quarantine attribute before it appears. SessionDrop never opens it.
- A notification offers "Show in Finder". You can drag files out of the "Received" tab into any app.

## Settings

| Setting | Default |
|---|---|
| Machines | none; added by you |
| When dropped on a row | Paste |
| Global hotkey | ⌃⌥⌘V (record or clear) |
| Folder for received files | `~/Downloads/SessionDrop` |
| Launch at login | off |
| Automatically check for updates | on |
| Message template | `[SessionDrop] Files from the owner:` + `{files}` + `Note: {note}` |

The template must start with `[SessionDrop]`. Placeholders are `{files}`, `{text}` and `{note}`. A template you changed is kept across updates. "Reset to default" returns to the template in your current language.

"Copy diagnostics" puts a short report on the clipboard for a bug report: the app and macOS versions, your settings and the state of each machine with its Claude Code version. It holds no session titles, folders, messages or file names.

## On the agent machine

| Command | What it does |
|---|---|
| `sessiondrop sessions` | live sessions as the app sees them |
| `sessiondrop doctor` | checks Claude Code, sockets, tmux, the CLAUDE.md block, permissions, leftovers from Podai |
| `sessiondrop setup` / `uninstall` | adds / removes the CLAUDE.md block and the git-excludes line |
| `sessiondrop send <file>… [--note t]` | for agents: send files to the owner |
| `sessiondrop gc` | clean up old inbox and outbox files (14 / 30 days, 10 GB total) |

**State:**
- `~/.sessiondrop/` (mode 0700) holds `outbox/`, the fallback `inbox/`, `state/` and `log/sessiondrop.log`. The log records actions and paths, never contents.
- Uploads go to `<session folder>/.sessiondrop/inbox/`, so the session can read them without a permission prompt. If that folder is not safe to write to (not yours, writable by others, a symlink), they go to `~/.sessiondrop/inbox/<session>/`.

The language of messages and of the CLAUDE.md block follows the machine's `LC_ALL`, `LC_MESSAGES` or `LANG` (Bulgarian for `bg_*`, otherwise English).

## Migrating from Podai

SessionDrop was called Podai up to version 0.1.2.

- **Mac:**
  1. Install SessionDrop and start it once. Your machines, template, receive folder, hotkey and received history are copied over. If "Launch at login" was on, SessionDrop registers itself.
  2. Quit and delete `Podai.app`.
  3. Remove Podai from System Settings → General → Login Items if it is still listed.
- **Each machine:** the app installs `~/.local/bin/sessiondrop` on the first connection. Then run `sessiondrop setup`, or press "Run sessiondrop setup" in Settings. Setup:
  - replaces the old `podai` block in `~/.claude/CLAUDE.md`;
  - adds `.sessiondrop/` to git excludes;
  - moves files still waiting in `~/.podai/outbox`.

  `sessiondrop doctor` tells you when something is left over. Delete `~/.local/bin/podai` when it says so.

## Troubleshooting

Start with `ssh <machine> sessiondrop doctor`.

| Symptom | Cause and fix |
|---|---|
| Machine shows "No connection" | Run `ssh <alias> true` in Terminal. If it fails there too, fix your ssh config or network. |
| "No helper" / "Helper is old" | Accept the install. A broken helper is replaced automatically. |
| A session is missing | It must run as your user on that machine and not in a container. Compare with `sessiondrop sessions` on the machine. |
| "Sent, waiting for approval" | The session skips permission prompts. Approve it in its terminal, or use Paste. |
| Paste went out as a message | The session had a question or menu open. Text pasted there would be lost. |
| Image path did not become `[Image #N]` | Claude Code attaches an image only when its path is pasted alone. SessionDrop pastes each image separately. |
| `adapter-compat` warning | Claude Code changed something SessionDrop reads. Only the affected level is off. Update SessionDrop. |
| Update fails | Look in Console.app for "Sparkle". The app must be in a writable folder, normally `/Applications`, not run from the DMG. |

## Compatibility

| Claude Code | Status |
|---|---|
| 2.1.319 | measured in detail (session files, socket format, tmux behaviour) |
| 2.1.353 | checked live: discovery, Paste, Send, `sessiondrop send` |
| other 2.1.x | usually fine. `sessiondrop doctor` reports "not a tested version" and turns off only what does not match. |

SessionDrop reads `<config>/sessions/<pid>.json` and the inbox socket path from it. A session is identified by process id and process start time, never by name.
