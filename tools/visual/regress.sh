#!/usr/bin/env bash
# Golden-frame visual regression, closing the "--capture makes this possible and
# nothing uses it yet" verification-debt item (GOAL.md).
#
# Scenes render inside /tmp/nitro-visual/fixture — a tiny source tree this
# script generates itself, so repository churn (adding a file, editing a doc)
# can never invalidate a golden. Each smoke window is routed to workspace 10,
# floated and size-pinned by its exact pid through with-routing.sh; existing
# editors and windows launched during the test are never matched.
# The comparison crops the two live regions out of every capture — the scripted-run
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
ROUTER="$PWD/tools/visual/with-routing.sh"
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
mkdir -p "$FIXTURE/sub/empty"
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

# --- scenes -----------------------------------------------------------------
# The script column uses | as the action separator, so scenes are kept in two
# parallel arrays (name + script) instead of one delimiter-ambiguous row. The
# leading wait in each script covers routing settle: the dispatcher runs on
# wall time while frames are presented one per ~8.3ms.
SCENE_NAMES=(editor tree tree_header picker search tree_zoom tree_parent tree_forward)
SCENE_SCRIPTS=("" "wait:200|click:30,148|wait:280|move:45,170|wait:280" "wait:200|click:60,60|wait:480" "M-q|wait:600" "M-c|type:gamma|wait:500" "wait:200|click:30,148|C-S-plus|C-S-plus|C-S-plus|C-S-plus|C-S-plus|C-S-plus|C-S-plus|C-S-plus|C-S-plus|C-S-plus|wait:280" "wait:200|click:87,113|wait:280" "wait:200|click:87,113|wait:100|click:122,113|wait:280")
FRAMES=1400
CAP=1340
# Crop below the live performance strip and tabs, down to the clock bar.
# The main band covers project identity, controls, expanded directories,
# hover, and selection; the compact tree_header crop covers the top row that
# now belongs to Explorer alongside the document tabs.
CROP_W=2560; CROP_H=1434; CROP_X=0; CROP_Y=136
fail=0
i=0
run_pid=""
cleanup_run() {
  if [[ -n "$run_pid" ]]; then
    kill -TERM "$run_pid" 2>/dev/null || true
    wait "$run_pid" 2>/dev/null || true
  fi
}
trap cleanup_run EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
rm -rf "$WORK/run"; mkdir -p "$WORK/run"
for scene in "${SCENE_NAMES[@]}"; do
  if [ -n "$ONE" ] && [ "$scene" != "$ONE" ]; then i=$((i+1)); continue; fi
  script="${SCENE_SCRIPTS[$i]}"; i=$((i+1))
  log="$WORK/run/$scene.log"
  script_args=()
  [ -n "$script" ] && script_args=(--script "$script")
  scene_dir="$FIXTURE"
  case "$scene" in tree_parent|tree_forward) scene_dir="$FIXTURE/sub" ;; esac
  ( cd "$scene_dir" && exec "$ROUTER" --size ${W}x${H} -- \
      "$NITRO" run --no-session --frames "$FRAMES" --window ${W}x${H} \
      --file "$FIXTURE/alpha.md" \
      "${script_args[@]}" --capture "$WORK/run/$scene.png" --capture-frame "$CAP" \
      > "$log" 2>&1 ) &
  run_pid=$!
  run_status=0
  wait "$run_pid" || run_status=$?
  run_pid=""
  if [[ "$run_status" != 0 ]]; then echo "[$scene] RUN FAIL (exit $run_status) — see $log"; fail=1; continue; fi
  # Compare only captures at the pinned logical size and expected monitor scale.
  dims=$(python3 -c "
import struct
d=open('$WORK/run/$scene.png','rb').read(33)
print('%dx%d' % struct.unpack('>II', d[16:24]))")
  if [ "$dims" != "$((W*2))x$((H*2))" ]; then
    echo "[$scene] SIZE FAIL: capture is $dims, expected $((W*2))x$((H*2)) (2x scale) — PID sizing failed or monitor scale changed"
    fail=1; continue
  fi
  # -strip: ImageMagick embeds per-file creation timestamps in tEXt chunks,
  # which would make byte-identical pixels hash differently every run.
  crop_x=$CROP_X; crop_y=$CROP_Y; crop_w=$CROP_W; crop_h=$CROP_H
  # The reclaimed row alongside the document tabs has its own compact golden,
  # proving the Explorer fills the former dead/decorative cap area without
  # admitting the live metrics to the main comparison band.
  if [ "$scene" = tree_header ]; then crop_x=0; crop_y=98; crop_w=280; crop_h=38; fi
  # Ten shared zoom steps reach 68px: the metrics/tabs end at 424 and
  # the clock bar starts at 1494. Keep live text out of this golden too.
  if [ "$scene" = tree_zoom ]; then crop_y=424; crop_h=1070; fi
  magick "$WORK/run/$scene.png" -strip -crop ${crop_w}x${crop_h}+${crop_x}+${crop_y} +repage "$WORK/run/$scene.crop.png"
  # The editor scene deliberately owns focus, so mask its blinking caret.
  # Tree-focused scenes now verify that the document caret is absent.
  case "$scene" in
    editor)
      magick "$WORK/run/$scene.crop.png" -fill '#101116' -draw 'rectangle 288,0 299,29' -strip "$WORK/run/$scene.crop.png" ;;
  esac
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
