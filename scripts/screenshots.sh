#!/bin/bash
# Capture the README screenshots into docs/screenshots/.
# Usage: scripts/screenshots.sh [--no-build]
#
# Opens a copy of scripts/screenshots/demo (a git repo with one uncommitted change) in a Debug
# build with a throwaway settings folder, drives it with FIEN_DEBUG_COMMANDS, and captures only
# Fien's window. Your own settings, session and any running copy of Fien are not touched.
# Fien isn't brought to the front, so typing elsewhere is safe. Keep the Mac awake and unlocked
# while it runs (about a minute); a window covering Fien's doesn't matter.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

[[ "${1:-}" == "--no-build" ]] || scripts/build.sh Debug
APP="$ROOT/build/DerivedData/Build/Products/Debug/Fien.app/Contents/MacOS/Fien"
[[ -x "$APP" ]] || { echo "error: $APP not found; run scripts/build.sh" >&2; exit 1; }

OUT="$ROOT/docs/screenshots"
WORK="$ROOT/build/screenshots"
HELPER="$WORK/window"
rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"
swiftc -O -o "$HELPER" scripts/screenshots/window.swift

# The demo project: committed, then one change left unstaged for the Changes view and diff.
DEMO="$WORK/Ledger"
cp -R scripts/screenshots/demo "$DEMO"
git -C "$DEMO" init -q
git -C "$DEMO" add -A
git -C "$DEMO" -c user.name=Fien -c user.email=fien@localhost commit -qm "Initial commit"
git -C "$DEMO" apply "$ROOT/scripts/screenshots/changes.patch"

# Never leave a Fien this script started running, even when a step fails.
CURRENT_PID=""
trap '[[ -n "$CURRENT_PID" ]] && kill "$CURRENT_PID" 2>/dev/null; true' EXIT

# shot <name> <debug commands> [settle seconds]
shot() {
  local name="$1" commands="$2" settle="${3:-3}"
  local support="$WORK/support-$name"
  mkdir -p "$support"
  # No language servers: sourcekit-lsp would build .build/ in the demo and show "Indexing".
  printf '{ "lsp": { "sourcekit-lsp": { "enabled": false } } }\n' >"$support/settings.json"
  FIEN_SUPPORT_DIR="$support" FIEN_SOCKET="$support/fien.sock" FIEN_DEBUG_COMMANDS="add_folder:$DEMO;$commands" "$APP" >"$WORK/$name.log" 2>&1 &
  local pid=$!
  CURRENT_PID=$pid
  # Debug commands run one per second after launch.
  local n; n=$(awk -F';' '{print NF}' <<<"$commands")
  sleep $((4 + n + settle))
  local win="" tries=0
  until win=$("$HELPER" "$pid" 2>/dev/null); do
    (( ++tries < 15 )) || { kill "$pid" 2>/dev/null; echo "error: no window for $name (log: $WORK/$name.log)" >&2; exit 1; }
    sleep 1
  done
  # A capture can fail while the window is being redrawn or the display is asleep; retry briefly.
  tries=0
  # The window is 1280 points wide; anything narrower is a scaled-down capture of a window that
  # isn't on screen yet (seen when it opens on another Space), so it counts as a failure.
  until screencapture -x -o -l "$win" "$OUT/$name.png" 2>/dev/null \
        && (( $(sips -g pixelWidth "$OUT/$name.png" | awk '/pixelWidth/ {print $2}') >= 1280 )); do
    (( ++tries < 5 )) || { kill "$pid" 2>/dev/null; echo "error: can't capture $name: is the display asleep or locked?" >&2; exit 1; }
    sleep 2
    win=$("$HELPER" "$pid" 2>/dev/null) || true
  done
  kill "$pid"; wait "$pid" 2>/dev/null || true
  CURRENT_PID=""
  echo "  $OUT/$name.png"
}

S="$DEMO/Sources/Ledger"
echo "Capturing:"
shot editor   "open:$DEMO/README.md;open:$S/Format.swift;open:$S/Ledger.swift"
shot markdown "open:$S/Ledger.swift;open:$DEMO/README.md"
shot diff     "open:$S/Ledger.swift;git_diff:Sources/Ledger/Ledger.swift"
shot palette  "open:$S/Ledger.swift;show_command_palette;palette_query:go to"
shot themes   "prefs_tab:themes" 6
