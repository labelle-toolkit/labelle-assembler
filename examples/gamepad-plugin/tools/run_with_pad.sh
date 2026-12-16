#!/usr/bin/env bash
# Run a built gamepad-plugin binary next to one uinput virtual pad and
# assert what it logged (labelle-assembler#953). Linux only; run as root
# (uinput and /dev/input/event* access), as labelle-gamepad's own CI does.
#
#   tools/run_with_pad.sh <binary> [--engine]
#
# Always asserts the plugin's view: the pad connects, the bottom face
# button is pressed once, the pad disconnects, and the run ends cleanly.
# With --engine it also asserts the engine's own gamepad input saw the
# pad and the press while the plugin had it open: the coexistence check
# for a backend with its own gamepad path (bgfx).
set -euo pipefail
BIN=$1
CHECK_ENGINE=${2:-}
HERE=$(cd "$(dirname "$0")" && pwd)
LOG=$(mktemp)

modprobe uinput 2>/dev/null || true

# The null backend stops at LABELLE_NULL_FRAMES; the script quits after
# 12 s of game time (~720 frames), so give it headroom.
LABELLE_NULL_FRAMES=900 "$BIN" >"$LOG" 2>&1 &
GAME=$!
trap 'kill "$GAME" 2>/dev/null || true; rm -f "$LOG"' EXIT
sleep 1 # let the game start and the plugin arm its source
python3 "$HERE/uinput_pad.py"
rc=0
wait "$GAME" || rc=$?

echo "--- game log ---"
cat "$LOG"
echo "----------------"

fail=0
expect() { # expect <min> <max> <pattern>
  local n
  n=$(grep -c -- "$3" "$LOG" || true)
  if [ "$n" -lt "$1" ] || [ "$n" -gt "$2" ]; then
    echo "FAIL: expected $1..$2 x '$3', got $n"
    fail=1
  else
    echo "OK: $n x '$3'"
  fi
}

[ "$rc" -eq 0 ] || { echo "FAIL: game exited with $rc"; fail=1; }
expect 1 1 "\[gamepad\] connected id=0"
expect 1 1 "\[gamepad\] pressed id=0 button=right_face_down"
expect 1 1 "\[gamepad\] disconnected id=0"
expect 1 1 "\[gamepad\] done frames="
if [ "$CHECK_ENGINE" = "--engine" ]; then
  # The engine numbers pads its own way: bgfx's GLFW path can list the
  # same uinput pad under another id (it reported id=1 next to an extra
  # id=0 entry on ubuntu-latest). What matters is that it saw a pad and
  # exactly one press of the button while the plugin held the device.
  expect 1 4 "\[engine\] connected id="
  expect 1 1 "\[engine\] pressed id=[0-9]* button=right_face_down"
fi

[ "$fail" -eq 0 ] && echo "== gamepad-plugin run: ALL PASS =="
exit $fail
