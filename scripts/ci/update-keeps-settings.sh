#!/usr/bin/env bash
# CI on the self-hosted Mac: an update with install-mac.sh keeps the owner's settings.
#   1. install <old-tag> from the releases into $SESSIONDROP_APP_DIR (a temp folder, never /Applications)
#   2. give it settings (machines, drop action, template, folder, no hotkey) in the net.fleetq.sessiondrop
#      domain, only if the runner user has none, deleted on exit; Application Support in a throwaway home
#   3. update with install-mac.sh (from SESSIONDROP_FROM_DIR, or <new-tag> from the releases)
#   4. start the new app: it must ssh to the saved machine (it read the settings), and the saved values
#      must be unchanged after it ran
# Usage: scripts/ci/update-keeps-settings.sh <old-tag> [<new-tag>]
# Env: SESSIONDROP_APP_DIR (required), GH_TOKEN, SESSIONDROP_FROM_DIR (local new zip).
set -euo pipefail

old=${1:?old tag}
new=${2:-}
apps=${SESSIONDROP_APP_DIR:?}
export SESSIONDROP_NO_OPEN=1
app="$apps/SessionDrop.app"
# TEST-NET-1 (RFC 5737): never assigned, so ssh hangs in connect and stays visible; no real machine.
machine="192.0.2.1"
# short: the app's ControlMaster socket is $HOME/Library/Caches/SessionDrop/cm/cm-<40 hex>, and a Unix socket
# path is limited to 104 bytes on macOS (a home under the runner's _work/_temp makes ssh fail at once)
home=$(mktemp -d /tmp/pdh.XXXXXX)
pid=""
created_domain=0
stop_app() {
  pkill -P "$pid" 2>/dev/null || true # its ssh children, by parent PID
  kill "$pid" 2>/dev/null || true
}
cleanup() {
  [ -z "$pid" ] || stop_app
  rm -rf "$home"
  [ "$created_domain" = 0 ] || defaults delete net.fleetq.sessiondrop 2>/dev/null || true
}
trap cleanup EXIT

# install-mac.sh quits every running SessionDropApp: on the shared Mac only run when none is running
if pgrep -x SessionDropApp >/dev/null; then
  echo "a SessionDropApp is already running on this Mac; not touching it" >&2
  exit 1
fi
# the installer runs with the throwaway home too, so a change it made to the settings would show below
inst() { HOME="$home" CFFIXED_USER_HOME="$home" scripts/install-mac.sh "$@"; } # gh uses GH_TOKEN

# the first release has nothing to update from: install it fresh, so the checks after this still run
if ! gh release view "$old" -R "${SESSIONDROP_REPO:-escapeboy/sessiondrop}" >/dev/null 2>&1; then
  echo "::notice::no release $old in ${SESSIONDROP_REPO:-escapeboy/sessiondrop}; fresh install of ${new:-the local build}, no update check"
  if [ -n "$new" ]; then inst "$new"; else inst; fi
  exit 0
fi

echo "== install $old"
SESSIONDROP_FROM_DIR= inst "$old"
"$app/Contents/Resources/helpers/sessiondrop-darwin-arm64" version | grep -q "\"helper\": *\"$old\""

echo "== settings of $old"
# UserDefaults ignores CFFIXED_USER_HOME on current macOS (seen on the runner: the app fell back to its
# default machine), so the settings go into the runner user's real domain. Only when that domain does
# not exist (no real SessionDrop settings on this Mac), and it is deleted again on exit.
domain=net.fleetq.sessiondrop
if defaults read "$domain" >/dev/null 2>&1; then
  echo "the runner user already has $domain settings; not touching them" >&2
  exit 1
fi
created_domain=1
mkdir -p "$home/Received" "$home/Library/Application Support/SessionDrop"
defaults write "$domain" settings.machines -array "$machine"
defaults write "$domain" settings.dropAction -string send
defaults write "$domain" settings.hotkeyCleared -bool true
defaults write "$domain" settings.receiveFolder -string "$home/Received"
defaults write "$domain" settings.launchAtLogin -bool false
defaults write "$domain" settings.template -string "Custom owner template {files} / {note}"
printf '[]' >"$home/Library/Application Support/SessionDrop/received-history.json"
snapshot() { defaults read "$domain" | grep 'settings\.' | sort; }
before=$(snapshot)
history_before=$(shasum -a 256 "$home/Library/Application Support/SessionDrop/received-history.json")

echo "== update"
if [ -n "$new" ]; then
  SESSIONDROP_FROM_DIR= inst "$new"
else
  inst
fi

echo "== start the new app on the kept settings"
CFFIXED_USER_HOME="$home" HOME="$home" "$app/Contents/MacOS/SessionDropApp" >"$home/app.log" 2>&1 &
pid=$!
seen=0
for _ in $(seq 1 300); do
  kids=$(ps -axo ppid=,command= | awk -v p="$pid" '$1 == p { $1 = ""; print }')
  if grep -q -- "$machine" <<<"$kids"; then
    seen=1
    break
  fi
  if grep -q ssh <<<"$kids"; then
    # the app read some other settings (the runner user's real ones): stop it before it goes further
    stop_app
    echo "the new app started ssh to another machine; the settings in $home were not used:" >&2
    echo "$kids" >&2
    exit 1
  fi
  sleep 0.05
done
kill -0 "$pid" || { echo "the new app exited after start" >&2; tail -20 "$home/app.log" >&2; exit 1; }
if [ "$seen" != 1 ]; then
  echo "-- diagnostics: app children, app log, main thread" >&2
  ps -axo pid=,ppid=,command= | awk -v p="$pid" '$1 == p || $2 == p' >&2
  tail -20 "$home/app.log" >&2
  ls -la "$home" "$home/Library" >&2 || true
  sample "$pid" 1 2>/dev/null | sed -n '/Call graph/,/Total number/p' | head -40 >&2 || true
fi
stop_app
wait "$pid" 2>/dev/null || true
pid=""
[ "$seen" = 1 ] || { echo "the new app did not connect to the saved machine $machine: settings not read" >&2; exit 1; }
echo "the new app connected to the saved machine $machine"

after=$(snapshot) # through cfprefsd, so unsaved writes of the app are seen too
if [ "$before" != "$after" ]; then
  echo "settings changed by the update or the new app:" >&2
  diff <(echo "$before") <(echo "$after") >&2 || true
  exit 1
fi
[ "$history_before" = "$(shasum -a 256 "$home/Library/Application Support/SessionDrop/received-history.json")" ] ||
  { echo "received history changed" >&2; exit 1; }
echo "settings kept:"
echo "$after"
