#!/usr/bin/env bash
# The ESP32's menu/console text through the Apple II text renderer by the
# video-bank mechanism (a2mega PSRAM-spine cores): the OSD text RAM in Apple
# text layout, osd_text_bank_mux, the a2mega apple_memory, hyperram_ports with
# the a2mega port map and apple_video_gen over a behavioural memory
# (hr_ctrl_model.sv). See the header of tb_osd_text_bank.sv for the cases.
# A second bench (tb_osd_text_overlay.sv) renders the same Apple-layout page
# through osd_text_overlay, the overlay renderer of the DDR3 cores and the
# a2p25.
#
# Usage: boards/a2mega/hdl/esp32/sim/run_osd_text_bank_sim.sh [bank|overlay|all]
# Env: OUT  work dir, default ${TMPDIR:-/tmp}/osd_text_bank_sim
# Requires Verilator >= 5 (timing support).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../../../.." && pwd)"
OUT="${OUT:-${TMPDIR:-/tmp}/osd_text_bank_sim}"
SUITE="${1:-all}"
mkdir -p "$OUT"
rc=0

run() {   # name, top, sources...
    local name="$1" top="$2"; shift 2
    if ! verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -O3 \
            --top-module "$top" --Mdir "$OUT/obj_$name" -o "V$top" \
            "$@" > "$OUT/verilate_$name.log" 2>&1; then
        echo "verilator build failed, see $OUT/verilate_$name.log"; tail -20 "$OUT/verilate_$name.log"; rc=1; return
    fi
    # the renderers and the benches read video.hex from the working directory
    ( cd "$REPO/hdl/video" && "$OUT/obj_$name/V$top" ) | tee "$OUT/$name.log"
}

if [[ "$SUITE" == "bank" || "$SUITE" == "all" ]]; then
    run bank tb_osd_text_bank \
        "$REPO/hdl/bus/a2bus_if.sv" "$REPO/hdl/memory/a2mem_if.sv" "$REPO/hdl/memory/mem_port_if.sv" \
        "$REPO/hdl/video/video_control_if.sv" "$REPO/hdl/video/pixel_stream_if.sv" \
        "$REPO/hdl/video/apple_video_gen.sv" \
        "$REPO/hdl/hyperram/hyperram_ports.sv" "$REPO/hdl/hyperram/hyperram_ports_if.sv" \
        "$REPO/boards/a2mega/hdl/memory/apple_memory.sv" \
        "$REPO/boards/a2mega/hdl/esp32/ddr3_debug_reader.sv" \
        "$REPO/boards/a2mega/hdl/esp32/osd_text_bank_mux.sv" \
        "$HERE/hr_ctrl_model.sv" "$HERE/tb_osd_text_bank.sv"
    grep -q "OSD_TEXT_BANK PASS" "$OUT/bank.log" 2>/dev/null || rc=1
fi
if [[ "$SUITE" == "overlay" || "$SUITE" == "all" ]]; then
    run overlay tb_osd_text_overlay \
        "$REPO/boards/a2mega/hdl/esp32/osd_text_overlay.sv" "$HERE/tb_osd_text_overlay.sv"
    grep -q "OSD_TEXT_OVERLAY PASS" "$OUT/overlay.log" 2>/dev/null || rc=1
fi
exit $rc
