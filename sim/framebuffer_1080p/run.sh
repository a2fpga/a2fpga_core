#!/usr/bin/env bash
# framebuffer_1080p write-side format change in the middle of an output frame.
# Usage: sim/framebuffer_1080p/run.sh [+START_SL=<apple lines before the first frame>]
#   DUT=<path>  alternative framebuffer_1080p.sv (e.g. an older revision)
# Requires Verilator >= 5.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OUT="${OUT:-${TMPDIR:-/tmp}/fb1080p_mode_switch}"
DUT="${DUT:-$REPO/hdl/video/framebuffer_1080p.sv}"
mkdir -p "$OUT"
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -O3 \
    --top-module tb_mode_switch --Mdir "$OUT" -o Vtb_mode_switch \
    "$REPO/hdl/memory/mem_port_if.sv" "$DUT" \
    "$REPO/hdl/hyperram/hyperram_ports.sv" "$REPO/hdl/hyperram/hyperram_ports_if.sv" \
    "$REPO/boards/a2mega/hdl/esp32/sim/hr_ctrl_model.sv" "$HERE/tb_mode_switch.sv" \
    > "$OUT/verilate.log" 2>&1 || { echo "verilator build failed, see $OUT/verilate.log"; tail -20 "$OUT/verilate.log"; exit 1; }
"$OUT/Vtb_mode_switch" "$@"
