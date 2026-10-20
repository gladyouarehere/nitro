#!/usr/bin/env bash
# The editor embeds this exact installer, so first-open and setup stay aligned.
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec bash "$script_dir/../../src/editor/go_tools_install.sh" "$@"
