#!/usr/bin/env bash
# Installed as PREFIX/bin/nitro; the editor and sidecar live in PREFIX/lib/nitro.
set -euo pipefail

launcher_path=$(realpath -e -- "${BASH_SOURCE[0]}")
editor="$(dirname -- "$launcher_path")/../lib/nitro/nitro"
[[ -f "$editor" && -x "$editor" ]] || { echo "Nitro editor is missing: $editor" >&2; exit 1; }

case "${1:-}" in
  --foreground)
    shift
    exec "$editor" "$@"
    ;;
  run|graph|stream|ghost|morph|replay|extensions|lsp-check|notebook|login|logout|auth|version|--version)
    exec "$editor" "$@"
    ;;
  --help|-h)
    printf 'Window launches detach from the terminal. Use nitro --foreground [PATH] to stay attached.\n'
    exec "$editor" "$@"
    ;;
esac

command -v setsid >/dev/null || { echo 'Nitro needs setsid (util-linux) to launch a detached window.' >&2; exit 1; }
log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/nitro"
log_file="$log_dir/launcher.log"
# Keep launch diagnostics private without changing the editor's file-creation mask.
(umask 077; mkdir -p -- "$log_dir"; touch -- "$log_file")
trap '' HUP
exec setsid --fork -- "$editor" "$@" </dev/null >>"$log_file" 2>&1
