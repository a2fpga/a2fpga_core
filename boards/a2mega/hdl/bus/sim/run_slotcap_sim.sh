#!/usr/bin/env bash
# Slot-capture bench: apple_bus + apple_memory against synthetic IIgs slot cycles with the
# /M2SEL and M2B0 windows placed freely (tb_slotcap.sv). Usage: run_slotcap_sim.sh [sticky]
# ("sticky" builds with +define+M2SEL_STICKY: the expectations of the sticky-OR /M2SEL fix).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/../../../../.." && pwd)"
OUT="${OUT:-${TMPDIR:-/tmp}/slotcap_sim}"; mkdir -p "$OUT"
DEF=""; [[ "${1:-}" == "sticky" ]] && DEF="+define+M2SEL_STICKY"
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -O2 $DEF \
    --top-module tb_slotcap --Mdir "$OUT/obj" -o Vtb_slotcap \
    "$REPO/hdl/bus/a2bus_if.sv" "$REPO/hdl/memory/a2mem_if.sv" "$REPO/hdl/memory/mem_port_if.sv" \
    "$REPO/hdl/bus/a2bus_timing.sv" "$REPO/hdl/bus/gs_detector.sv" "$REPO/hdl/support/cdc.sv" "$REPO/hdl/support/cdc_2ff.sv" \
    "$REPO/boards/a2mega/hdl/bus/apple_bus.sv" "$REPO/boards/a2mega/hdl/bus/slot_capture_check.sv" "$REPO/boards/a2mega/hdl/memory/apple_memory.sv" "$HERE/tb_slotcap.sv" \
    > "$OUT/verilate.log" 2>&1 || { echo "verilator FAILED - $OUT/verilate.log"; grep -E "%Error" "$OUT/verilate.log" | head -20; exit 1; }
"$OUT/obj/Vtb_slotcap" | tee "$OUT/sim.log"
grep -q "^PASS" "$OUT/sim.log"
