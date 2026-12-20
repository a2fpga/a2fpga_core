#!/usr/bin/env bash
# dphy_sym_fifo_mem: the five-SDPB storage against the flop array, using
# Gowin's own primitive model (needs the Gowin IDE's simlib; set GOWIN_SIMLIB
# to .../IDE/simlib/gw5a/prim_sim.v if it is not in the default place).
set -euo pipefail
cd "$(dirname "$0")"
LIB="${GOWIN_SIMLIB:-/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/simlib/gw5a/prim_sim.v}"
OUT="${TMPDIR:-/tmp}/dphy_fifo_sim"; mkdir -p "$OUT"
awk '/^module dphy_sym_fifo_mem/,/^endmodule/' ../../boards/a2p25/hdl/dp/transceiver_bank_dphy.sv > "$OUT/mem.v"
iverilog -g2012 -s tb -o "$OUT/t.vvp" tb_dphy_sym_fifo_mem.v "$OUT/mem.v" "$LIB"
vvp "$OUT/t.vvp" | tail -2
