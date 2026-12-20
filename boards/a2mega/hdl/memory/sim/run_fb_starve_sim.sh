#!/usr/bin/env bash
# Scan-out line fetch under CPU screen-write load on the a2mega PSRAM spine
# (the GS/OS 8-line-stale band, 2026-12-12). See the header of tb_fb_starve.sv.
#
# Usage: boards/a2mega/hdl/memory/sim/run_fb_starve_sim.sh [plusargs...]
#   COALESCE=0|1   apple_memory SHADOW_WR_COALESCE (default 1)
#   +WR_FAST=<n>   clk cycles per write in the fast phase (default 53)
# Expect with COALESCE=1: 0 rows_bad in every phase. COALESCE=0 shows the
# fault in the "fast writes" phase (every wrong sample is line L-8).
# Env: OUT work dir, default ${TMPDIR:-/tmp}/fb_starve_sim. Requires Verilator >= 5.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../../.." && pwd)"
CO="${COALESCE:-1}"
OUT="${OUT:-${TMPDIR:-/tmp}/fb_starve_sim}/co$CO"
mkdir -p "$OUT"
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -O3 \
    -DSTRETCH_PCT=5 -DCOALESCE=$CO \
    --top-module tb_fb_starve --Mdir "$OUT" -o Vtb_fb_starve \
    "$REPO/hdl/bus/a2bus_if.sv" "$REPO/hdl/memory/a2mem_if.sv" "$REPO/hdl/memory/mem_port_if.sv" \
    "$REPO/hdl/video/video_control_if.sv" "$REPO/hdl/video/pixel_stream_if.sv" \
    "$REPO/hdl/video/vgc_gen.sv" "$REPO/hdl/video/framebuffer_writer.sv" \
    "$REPO/hdl/video/framebuffer_1080p.sv" \
    "$REPO/hdl/hyperram/hyperram_ports.sv" "$REPO/hdl/hyperram/hyperram_ports_if.sv" \
    "$REPO/boards/a2mega/hdl/memory/apple_memory.sv" \
    "$REPO/boards/a2mega/hdl/esp32/sim/hr_ctrl_model.sv" "$HERE/tb_fb_starve.sv" \
    > "$OUT/verilate.log" 2>&1 || { echo "verilator build failed, see $OUT/verilate.log"; tail -20 "$OUT/verilate.log"; exit 1; }
"$OUT/Vtb_fb_starve" "$@"
