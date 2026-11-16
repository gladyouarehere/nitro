#!/usr/bin/env bash
# Run one smoke window in agent-only compositor space and ALWAYS drop the
# compositor-global routing rule afterwards, including on failure or SIGINT.
#
# The rule matches class ^nitro$, so while it exists it also catches a nitro
# window the user launches: that window lands on workspace 10 (bar label "0")
# and cannot be focused. A window caught that way stays unfocusable even after
# the rule is dropped, so the rule must never outlive the command that needs it.
#
# Usage: tools/visual/with-routing.sh WIDTH HEIGHT -- COMMAND [ARGS...]
#   WIDTH HEIGHT are the logical window size the rule pins (e.g. 1280 800).
#   COMMAND must run the window in the foreground; a detached launcher returns
#   before the window exists and loses the rule's protection.
set -euo pipefail

usage() {
  echo "usage: tools/visual/with-routing.sh WIDTH HEIGHT -- COMMAND [ARGS...]" >&2
  exit 2
}

[[ $# -ge 4 && $3 == -- ]] || usage
width=$1
height=$2
shift 3

command -v hyprctl >/dev/null || { echo "with-routing: hyprctl is required" >&2; exit 2; }

# pid, workspace and title of every class-nitro window, one per line.
nitro_clients() {
  hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
try:
    clients = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for client in clients:
    if client.get("class") != "nitro":
        continue
    workspace = client.get("workspace") or {}
    print(client.get("pid", 0), workspace.get("name") or workspace.get("id"), client.get("title", ""))
'
}

if [[ -n "$(nitro_clients)" ]]; then
  echo "with-routing: a nitro window is already open; refusing to install the global rule." >&2
  echo "with-routing: close it first (it would be routed to workspace 10 and lose focus)." >&2
  exit 3
fi

cleanup() {
  status=$?
  hyprctl reload >/dev/null 2>&1 || true
  strays=$(nitro_clients | awk '$2 == 10 || $2 == "10"' || true)
  if [[ -n "$strays" ]]; then
    echo "with-routing: nitro window(s) still parked on workspace 10 after cleanup:" >&2
    while read -r pid workspace title; do
      printf '  pid=%s workspace=%s title=%s\n' "$pid" "$workspace" "$title" >&2
    done <<< "$strays"
    echo "with-routing: close the smoke window with: hyprctl dispatch closewindow class:^nitro\$" >&2
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Drop any rule a previous crashed batch may have left before adding this one.
hyprctl reload >/dev/null 2>&1 || true
hyprctl eval "hl.window_rule({ match = { class = \"^nitro$\" }, workspace = \"10 silent\", no_focus = true, no_initial_focus = true, float = true, size = \"$width $height\" })" >/dev/null

"$@"
