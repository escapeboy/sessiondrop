# SessionDrop

Drop files, screenshots and text from your Mac's menu bar straight into a running Claude Code session on another machine. Agents send files back the same way.

> SessionDrop is an independent open-source project. It is not made, endorsed or supported by Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic.

<p align="center"><img src="docs/screens/01-sessions-default-light.png" width="420" alt="The SessionDrop popover with sessions on one machine"></p>

## Why

You run Claude Code on a server, a build box or a second Mac, inside tmux or in the background. You want it to see a screenshot, a log file or a snippet from your laptop. Today that means `scp`, copying the remote path and pasting it into the right terminal. SessionDrop turns that into one drag.

## What it does

- **Drop onto a session.** Drag a file, an image or selected text onto the menu-bar icon or onto a session row. SessionDrop uploads it over `ssh` to the machine where the session runs.
- **Path on your clipboard, always.** The remote path is put on your Mac's clipboard first, so nothing is lost even if delivery fails.
- **Two ways to deliver:**
  - **Paste** puts the path or text into the session's input line through tmux. It never presses Enter, so you decide when to submit.
  - **Send** delivers it as a message through the session's inbox socket. It works without tmux too.
- **Paste the clipboard.** "Paste" and "Send" in a row use what is on your clipboard: files, an image (saved as PNG) or text.
- **Files back from agents.** An agent runs `sessiondrop send report.pdf`. The file appears in the "Received" tab and in `~/Downloads/SessionDrop/<machine>/<session>/`. It is marked as downloaded from the internet (quarantine) and is never opened by SessionDrop.
- **Many machines.** Sessions are grouped per machine. Recently used sessions come first, and background (headless) sessions are folded away.
- **Keyboard first.** Global hotkey ⌃⌥⌘V. Type to search, Enter pastes, ⌥Enter sends, ⌘1–⌘9 pick a row.
- **Updates itself.** Signed, notarized releases with automatic updates (Sparkle). The helper on each machine is updated by the app.
- **English and Bulgarian**, following your macOS language.

There is no server and no open port. Everything runs through your own `ssh` and `~/.ssh/config`, so ProxyCommand, jump hosts, ssh-agent and hardware keys work as they do in your terminal.

## Requirements

| | |
|---|---|
| Mac | macOS 14 Sonoma or later, Apple silicon |
| Agent machine | Linux (x86-64 or arm64) or macOS (Apple silicon), reachable with `ssh <alias>` without a password prompt |
| Claude Code | 2.1.319 and 2.1.353 are tested; other versions usually work (see [compatibility](docs/user-guide.md#compatibility)) |
| tmux | Optional. Needed for "Paste" into the input line. Without it, "Send" and the clipboard still work. |

## Install

**Homebrew:**

```sh
brew tap escapeboy/tap
brew trust escapeboy/tap      # recent Homebrew asks you to trust a third-party tap once
brew install --cask sessiondrop
```

**Script** (checks the signature, notarization and checksums, keeps your settings on update):

```sh
curl -fsSL https://raw.githubusercontent.com/escapeboy/sessiondrop/main/scripts/install-mac.sh | bash
```

**Manual:** download `SessionDrop-<version>.dmg` from [Releases](https://github.com/escapeboy/sessiondrop/releases) and drag the app to Applications.

The app is signed with a Developer ID and notarized by Apple.

## First start

1. Check from Terminal on your Mac that `ssh <alias> true` works without a password prompt.
2. Start SessionDrop. Settings open, because there is no machine yet. Enter the alias from `~/.ssh/config` and press "Add".
3. SessionDrop uploads its helper (a small static binary) to `~/.local/bin/sessiondrop` on that machine.
4. It then asks once whether to run `sessiondrop setup`. Setup adds a short block to `~/.claude/CLAUDE.md` that tells agents what SessionDrop messages are and how to send you files. It also adds `.sessiondrop/` to your global git excludes.
5. Click the menu-bar icon. Your sessions are listed.

Step-by-step with screenshots, all settings, and what happens on each machine: **[User guide](docs/user-guide.md)**.

## Updating

- SessionDrop checks for updates once a day. You can also use "Check for Updates…" in the app menu, or turn automatic checks off in Settings.
- Updates are signed twice: the app with Apple's Developer ID, and the download with an EdDSA key whose public half is built into the app.
- The helper on each machine is replaced automatically on the next connection when the app carries a newer one.
- Coming from **Podai** (the earlier name): install SessionDrop and start it once. Your machines, template, folder and hotkey are copied over. Then run `sessiondrop setup` on each machine (or press "Run setup" in Settings) to replace the old CLAUDE.md block. See [migration](docs/user-guide.md#migrating-from-podai).

## Uninstall

On each machine, run `sessiondrop uninstall`, then `rm ~/.local/bin/sessiondrop`. `~/.sessiondrop` stays, because it may hold files you have not received yet.

On the Mac:

1. Quit SessionDrop and delete `/Applications/SessionDrop.app`.
2. To remove the settings too: `defaults delete net.fleetq.sessiondrop`, then `rm -rf ~/Library/Application\ Support/SessionDrop ~/Library/Caches/SessionDrop`.

With Homebrew: `brew uninstall --zap sessiondrop`.

## Documentation

| | |
|---|---|
| [User guide](docs/user-guide.md) | Install, machines, delivery levels, received files, settings, troubleshooting, compatibility |
| [Architecture](docs/architecture.md) | How the app, the helper and Claude Code fit together; the protocol |
| [FAQ](docs/faq.md) | Short answers, including how SessionDrop compares with similar tools |
| [Security](SECURITY.md) | What SessionDrop can and cannot do on your machines; how to report a problem |
| [Contributing](CONTRIBUTING.md) | Building, testing, pull requests |
| [Changelog](CHANGELOG.md) | |

## Limitations

- **Undocumented Claude Code internals.** SessionDrop finds sessions through Claude Code's session files, and its message format for the inbox socket is not documented. All of this sits behind one adapter, and a delivery level is switched off when something does not match. A Claude Code update can still break discovery or delivery until SessionDrop is updated.
- **Messages are not keystrokes.** Claude Code presents a socket message as coming "from another Claude session, not typed by your user". The agent may decline to act on it. Use "Paste" and press Enter yourself when you want the agent to act.
- Sessions inside containers are not found.
- A Claude Code installed with npm that uses a `CLAUDE_CONFIG_DIR` outside `~/.claude*` is not found either.
- Folders cannot be dropped.

## License

[MIT](LICENSE)
