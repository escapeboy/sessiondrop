# Contributing

Thanks for looking. SessionDrop is small and kept small. Its scope is files and text into running Claude Code sessions, and files back out. Before you build something larger, open an issue first.

## Ground rules

- **No network listener and no daemon.** Everything goes through the system `ssh`.
- **SessionDrop never presses Enter in a terminal.**
- **Claude Code internals stay in `helper/internal/cc`.** Nothing else knows paths, file formats or field names of Claude Code. When they do not match, a delivery level is turned off. The command does not fail.
- **Tests before fixes.** A bug fix comes with a test that fails without the fix.
- **No telemetry.**

## Building and testing

| Part | Command |
|---|---|
| Helper (Go, standard library only) | `cd helper && go vet ./... && go test ./...` |
| SessionDropCore and sessiondropctl (Swift 6, Linux or macOS) | `cd mac && swift test` |
| SessionDrop.app (macOS 14+, arm64) | `cd mac && swift build --product SessionDropApp && swift test` |
| Without local toolchains | `scripts/go.sh test ./...`, `scripts/swift.sh test` (Docker) |

- The app follows the macOS language (English unless it is Bulgarian). `SESSIONDROP_LANG=en` or `bg` overrides it. Swift tests set Bulgarian themselves (`SessionDropTestCase`).
- Dev builds of the helper only deliver to sessions whose name starts with `sessiondrop-e2e-`. Use that name for live tests. Release builds turn this off with `-ldflags`, and CI checks the release binaries.
- Test data uses invented hosts, users and paths (`devbox`, `/home/dev/src/...`). Keep it that way: no real host names, user names or paths in tests, fixtures or screenshots.

## Pull requests

- Keep one change per PR, with a short description of what and why.
- CI must be green. In the public repository it runs on GitHub-hosted runners.
- Write code, comments and commit messages in English. Design notes in `docs/` are in Bulgarian. Add an English summary if you change one.
