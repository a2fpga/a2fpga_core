#!/usr/bin/env bash
# The keyboard-injection bench (tb_gs_kbd.sv): gs_accel with the gs_kbd_inject
# queue, the test program kbd_test.s, in native, paced and fast mode.
# Usage: boards/a2mega/hdl/twgs/sim/kbd/run_gs_kbd_sim.sh [+trace] [+vcd]
# Env: OUT  work dir, default ${TMPDIR:-/tmp}/gs_kbd_sim
# Requires Verilator >= 5 (timing support), ca65/ld65.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TWGS="$(cd "$HERE/../.." && pwd)"
FAST="$TWGS/fast"
OUT="${OUT:-${TMPDIR:-/tmp}/gs_kbd_sim}"
mkdir -p "$OUT"

ca65 --cpu 65816 -o "$OUT/kbd_test.o" -l "$OUT/kbd_test.lst" "$HERE/kbd_test.s" || exit 1
ld65 -C "$HERE/kbd_rom.cfg" -o "$OUT/kbd_test.rom" "$OUT/kbd_test.o" || exit 1
if [[ "$(wc -c < "$OUT/kbd_test.rom" | tr -d ' ')" != "131072" ]]; then
    echo "test ROM is not 131072 bytes"; exit 1
fi

FILES=( "$FAST/F65C816_pkg.sv" "$FAST/mcode.sv" "$FAST/AddSubBCD.sv" "$FAST/ALU.sv" "$FAST/AddrGen.sv"
        "$FAST/AddrBus.sv" "$FAST/F65C816.sv"
        "$TWGS/gs_socket_phy.sv" "$TWGS/gs_mmu_decode.sv" "$TWGS/gs_mmu_replica.sv" "$TWGS/gs_accel_broker.sv"
        "$TWGS/gs_accel_romcopy.sv" "$TWGS/gs_accel_rules.sv" "$TWGS/gs_accel_exp.sv" "$TWGS/gs_bram16be.sv"
        "$TWGS/gs_accel_trace.sv" "$TWGS/gs_accel.sv" "$TWGS/gs_kbd_inject.sv" "$HERE/tb_gs_kbd.sv" )

verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -O3 +define+F65C816_MCODE_ROM \
    --top-module tb_gs_kbd --Mdir "$OUT/obj" -o Vtb_gs_kbd "${FILES[@]}" > "$OUT/verilate.log" 2>&1 \
    || { echo "verilator FAILED - see $OUT/verilate.log"; grep -E "%Error|error:" "$OUT/verilate.log" | head -20; exit 1; }

fail=0
for mode in native paced fast; do
    ( cd "$OUT" && ./obj/Vtb_gs_kbd "+rom=$OUT/kbd_test.rom" "+mode=$mode" "$@" ) | tee "$OUT/run_$mode.log"
    grep -q "^PASS" "$OUT/run_$mode.log" || { echo "FAIL: +mode=$mode"; fail=1; }
done
[[ $fail -eq 0 ]] && echo "ALL PASS (native, paced, fast)"
exit $fail
