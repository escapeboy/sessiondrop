# FAQ

**Does SessionDrop need anything running on my server?**
No. It runs a small helper over `ssh` when needed. The helper does not listen on a port and does not stay running.

**Which ssh setups work?**
Anything your Terminal's `ssh <alias>` can do: keys, ssh-agent, hardware keys, ProxyCommand, ProxyJump and SOCKS. The login must not ask for a password, because the app cannot answer a prompt.

**Can it press Enter for me?**
No, and that is on purpose. Paste leaves the text in the input line. Send delivers a message that Claude Code may act on by itself, or hold for approval in sessions without permission prompts.

**Why did the agent refuse what I sent?**
Claude Code tells the agent that a socket message comes from another Claude session, not from you. Use Paste and press Enter yourself.

**Does it work without tmux?**
Yes. Send and the clipboard work without tmux. Paste into the input line needs the session to run in a tmux pane.

**Does it read my conversations?**
No. It reads only session metadata: pid, folder, name, state and socket path. It never reads transcripts.

**Where do my files go on the server?**
Into `<session folder>/.sessiondrop/inbox/`, which is in your global git excludes after setup. If that folder is not safe, they go to `~/.sessiondrop/inbox/<session>/`. `sessiondrop gc` removes them after 14 days.

**Can agents send me anything they like?**
They can send any file they can read, if the CLAUDE.md block from setup is there. Remove it with `sessiondrop uninstall`. Received files are quarantined, never opened, and limited per file and per day.

**Windows or Linux desktop?**
Not supported. The app is macOS only. The helper runs on Linux and macOS agent machines.

**Is this an Anthropic product?**
No. It is an independent open-source tool. It relies on parts of Claude Code that are not documented, see [Limitations](../README.md#limitations).

## How does it compare with similar tools?

From each project's own documentation, checked in December 2026:

| Project | What it does | Picks a running Claude Code session | Agent sends files back |
|---|---|---|---|
| [Claude Code Remote Control](https://code.claude.com/docs/en/remote-control) | Use a local session from claude.ai or the Claude app; attach files there | yes | not described |
| [sshshot](https://github.com/flamerged/sshshot) | Uploads new screenshots over SSH, puts the remote path on the clipboard | no | no |
| [clipaste](https://github.com/hqhq1025/clipaste) | Screenshot paste for terminal AI tools via an SSH tunnel and a local HTTP server | no | no |
| [clipssh](https://github.com/samuellawrentz/clipssh) | CLI: uploads the clipboard image, copies the remote path | no | no |
| [claude-paste](https://github.com/humanrace-ai/claude-paste) | VS Code extension: clipboard image to the remote host, path into the terminal | VS Code terminal | no |
