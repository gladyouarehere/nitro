#!/usr/bin/env bash
# Golden-frame visual regression, closing the "--capture makes this possible and
# nothing uses it yet" verification-debt item (GOAL.md).
#
# Scenes render inside /tmp/nitro-visual/fixture — a tiny source tree this
# script generates itself, so repository churn (adding a file, editing a doc)
# can never invalidate a golden. The window is routed to workspace 10, floated
# and size-pinned with Hyprland dispatchers, because `hl.window_rule` evaluated
# through hyprctl is a silent no-op on this build (2026-09-11, see PROGRESS.md)
# and a tiled window's geometry depends on whatever else shares the slot. The
# comparison crops the two live regions out of every capture — the scripted-run
# performance strip (reports its own frame timings, so it differs every run)
# and the bottom bar (local clock) — and hashes the remaining band against
# tools/visual/golden/<scene>.png. Same binary, same GPU, same monitor scale:
# the cropped band is expected to be bit-identical.
#
# Usage:
#   tools/visual/regress.sh             # render each scene and compare
#   tools/visual/regress.sh --update    # render and (over)write the goldens
#   tools/visual/regress.sh --one NAME  # compare a single scene
#
# The workspace-10 routing touches the user's compositor for the duration of
# the run only; windows there are unfocused and invisible unless the user
# switches to slot 0/Super+0. Nothing here installs persistent config.
set -u
cd "$(dirname "$0")/../.."
NITRO="$PWD/zig-out/bin/nitro"
WORK=/tmp/nitro-visual
FIXTURE=$WORK/fixture
GOLDEN=tools/visual/golden
W=1280; H=800
UPDATE=0; ONE=""
case "${1:-}" in
  --update) UPDATE=1 ;;
  --one) ONE="${2:?--one needs a scene name}" ;;
  "") ;;
  *) echo "usage: tools/visual/regress.sh [--update | --one SCENE]"; exit 2 ;;
esac

command -v magick >/dev/null || { echo "magick is required (crop + hash input)"; exit 2; }
command -v hyprctl >/dev/null || { echo "hyprctl is required (workspace routing)"; exit 2; }
[ -x "$NITRO" ] || { echo "missing $NITRO — run zig build -Doptimize=ReleaseFast first"; exit 2; }

# --- fixture ----------------------------------------------------------------
# Deterministic content; "gamma" appears twice so the search scene has real
# hits, and the zig file exercises plain-text fallback rendering (no zls).
# The directory is reset wholesale so stray files from manual smokes can
# never leak into a golden.
rm -rf "$FIXTURE"
mkdir -p "$FIXTURE/sub"
cat > "$FIXTURE/alpha.md" <<'EOF'
# Alpha fixture

The quick brown fox jumps over the lazy dog.
gamma is the third letter of the Greek alphabet.
Gamma rays sit at the far end of the spectrum.
EOF
cat > "$FIXTURE/beta.zig" <<'EOF'
const std = @import("std");

pub fn main() void {
    std.debug.print("beta fixture\n", .{});
}
EOF
cat > "$FIXTURE/sub/gamma.md" <<'EOF'
Gamma notes

gamma again, for the search scene.
EOF
# --- routing ----------------------------------------------------------------
# `hl.window_rule` evaluated through hyprctl registers a persistent runtime
# rule (it dies on the next `hyprctl reload`, which the exit trap performs).
# Two quirks make a clients(5)-based verification useless: the listed size is
# logical, and the window quietly disappears from `hyprctl clients` a couple
# of seconds after mapping even though the surface stays alive and the
# swapchain capture reads back fine. So the rule is installed blind and the
# per-scene dimension guard (2560x1600 = 1280x800 logical at this monitor's
# 2x scale) is the routing check: a window the rule missed tiles on the
# current workspace, the capture changes size, and the run fails loudly.
install_rule() {
  hyprctl eval 'hl.window_rule({ match = { class = "^nitro$" }, workspace = "10 silent", no_focus = true, no_initial_focus = true, float = true, size = "1280 800" })' >/dev/null 2>&1
}
trap 'hyprctl reload >/dev/null 2>&1; hyprctl configerrors >/dev/null 2>&1' EXIT

# --- scenes -----------------------------------------------------------------
# The script column uses | as the action separator, so scenes are kept in two
# parallel arrays (name + script) instead of one delimiter-ambiguous row. The
# leading wait in each script covers routing settle: the dispatcher runs on
# wall time while frames are presented one per ~8.3ms.
SCENE_NAMES=(editor tree picker search)
SCENE_SCRIPTS=("" "wait:200|click:14,122|wait:280" "M-q|wait:600" "M-c|type:gamma|wait:500")
FRAMES=1400
CAP=1340
# Crop band (physical px on this host's 2x scale): excludes the performance
# strip plus tab bar (top ~210px) and the bottom bar with the local clock
# (~200px). No scene shows a toast, so the toast rows under the tabs are safe
# to include — they carry the picker overlays, which are the point.
CROP_W=2560; CROP_H=1190; CROP_X=0; CROP_Y=210
fail=0
i=0
install_rule
for scene in "${SCENE_NAMES[@]}"; do
  if [ -n "$ONE" ] && [ "$scene" != "$ONE" ]; then i=$((i+1)); continue; fi
  script="${SCENE_SCRIPTS[$i]}"; i=$((i+1))
  rm -rf "$WORK/run"; mkdir -p "$WORK/run"
  log="$WORK/run/$scene.log"
  script_args=()
  [ -n "$script" ] && script_args=(--script "$script")
  ( cd "$FIXTURE" && exec "$NITRO" run --frames "$FRAMES" --window ${W}x${H} \
      --file "$FIXTURE/alpha.md" \
      "${script_args[@]}" --capture "$WORK/run/$scene.png" --capture-frame "$CAP" \
      > "$log" 2>&1 ) &
  run_pid=$!
  wait $run_pid || { echo "[$scene] RUN FAIL (exit $?) — see $log"; fail=1; continue; }
  # Dimension guard first: the rule pins the floating window to exactly
  # WxH logical, and the golden band is only comparable at the same scale.
  # Anything else means the rule missed (window tiled) or the monitor scale
  # changed; both need eyes before any hash comparison can mean anything.
  dims=$(python3 -c "
import struct
d=open('$WORK/run/$scene.png','rb').read(33)
print('%dx%d' % struct.unpack('>II', d[16:24]))")
  if [ "$dims" != "$((W*2))x$((H*2))" ]; then
    echo "[$scene] SIZE FAIL: capture is $dims, expected $((W*2))x$((H*2)) (2x scale) — routing rule missed or monitor scale changed"
    fail=1; continue
  fi
  # -strip: ImageMagick embeds per-file creation timestamps in tEXt chunks,
  # which would make byte-identical pixels hash differently every run.
  magick "$WORK/run/$scene.png" -strip -crop ${CROP_W}x${CROP_H}+${CROP_X}+${CROP_Y} +repage "$WORK/run/$scene.crop.png"
  if [ "$UPDATE" != 1 ]; then
    mkdir -p "$WORK/fail"; cp "$WORK/run/$scene.crop.png" "$WORK/fail/$scene.crop.png" 2>/dev/null || true
  fi
  new=$(sha256sum "$WORK/run/$scene.crop.png" | cut -d' ' -f1)
  gold="$GOLDEN/$scene.crop.png"
  if [ "$UPDATE" = 1 ]; then
    mkdir -p "$GOLDEN"
    cp "$WORK/run/$scene.crop.png" "$gold"
    echo "[$scene] GOLDEN UPDATED  $new"
  elif [ ! -f "$gold" ]; then
    echo "[$scene] NO GOLDEN (run with --update after eyeballing $WORK/run/$scene.crop.png)"
    fail=1
  else
    old=$(sha256sum "$gold" | cut -d' ' -f1)
    if [ "$old" = "$new" ]; then echo "[$scene] PASS"; else
      echo "[$scene] FAIL — band differs from golden; current band kept at $WORK/run/$scene.crop.png"
      fail=1
    fi
  fi
done

exit $fail
