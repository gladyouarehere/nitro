#!/usr/bin/env bash
# Move one smoke window out of the user's view without installing any
# compositor-global rule. The window is matched by the child process's pid and
# dispatched to workspace 10 (the bar's "0" slot) silently, so no other nitro
# window — and none the user launches meanwhile — is ever touched.
#
# The window is briefly visible/focused on the current workspace while it maps,
# before the pid dispatch lands. That is the price of not using a global rule.
#
# Usage: tools/visual/with-routing.sh [--size WxH] -- COMMAND [ARGS...]
#   COMMAND must run the window in the foreground (e.g. ./zig-out/bin/nitro ...),
#   not the installed launcher: the launcher forks, so the pid no longer matches
#   the client and the dispatch would miss it.
set -euo pipefail

usage() {
  echo "usage: tools/visual/with-routing.sh [--size WxH] -- COMMAND [ARGS...]" >&2
  exit 2
}

size=""
if [[ ${1:-} == --size ]]; then
  [[ ${2:-} =~ ^[1-9][0-9]*x[1-9][0-9]*$ ]] || usage
  size=$2
  shift 2
fi

[[ $# -ge 2 && $1 == -- ]] || usage
shift

command -v hyprctl >/dev/null || { echo "with-routing: hyprctl is required" >&2; exit 2; }

"$@" &
child=$!
cleanup() {
  if kill -0 "$child" 2>/dev/null; then
    kill -TERM "$child" 2>/dev/null || true
    for _ in {1..20}; do
      kill -0 "$child" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
# The app maps its window in its first frames; wait for that pid to appear.
window_pid=""
for _ in $(seq 1 50); do
  window_pid=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
try:
    clients = json.load(sys.stdin)
except Exception:
    sys.exit(0)
child = int(sys.argv[1])
for client in clients:
    if client.get("pid") == child and client.get("class") == "nitro":
        print(child)
        break
' "$child" || true)
  [[ -n "$window_pid" ]] && break
  kill -0 "$child" 2>/dev/null || break
  sleep 0.1
done

if [[ -n "$window_pid" ]]; then
  # pid-scoped dispatch: only this exact window can match, even if the user has
  # other nitro windows open or launches one while the smoke runs.
  hyprctl repl "hl.dispatch(hl.dsp.window.move({ workspace = \"10\", follow = false, window = \"pid:$window_pid\" }))" >/dev/null 2>&1 || true
  if [[ -n "$size" ]]; then
    hyprctl repl "hl.dispatch(hl.dsp.window.float({ action = \"on\", window = \"pid:$window_pid\" }))" >/dev/null
    hyprctl repl "hl.dispatch(hl.dsp.window.resize({ x = ${size%x*}, y = ${size#*x}, relative = false, window = \"pid:$window_pid\" }))" >/dev/null
  fi
else
  echo "with-routing: no nitro window from pid $child appeared; leaving it untouched" >&2
fi

status=0
wait "$child" || status=$?
exit "$status"
