#!/bin/sh
# Uthernet II card bench (hdl/uthernet2/uthernet2.sv): indirect data port on a
# bus with an early data strobe (a2p25/a2mega timing). Requires Verilator.
set -e
cd "$(dirname "$0")"
verilator --binary --timing -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNSIGNED \
    -Wno-CASEINCOMPLETE -Wno-TIMESCALEMOD -Wno-fatal -j 4 \
    --top-module tb_uthernet2 -o tb_uthernet2 \
    ../../hdl/bus/a2bus_if.sv ../../hdl/slots/slot_if.sv ../../hdl/uthernet2/uthernet2.sv \
    tb_uthernet2.sv
./obj_dir/tb_uthernet2 | tee uthernet2_run.log
grep -q "UTHERNET2 RESULT: PASS" uthernet2_run.log

# Same card with the packet buffers in external memory (BUF_EXTERNAL=1)
verilator --binary --timing -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNSIGNED \
    -Wno-CASEINCOMPLETE -Wno-TIMESCALEMOD -Wno-fatal -j 4 \
    --top-module tb_uthernet2_ext -o tb_uthernet2_ext \
    ../../hdl/bus/a2bus_if.sv ../../hdl/slots/slot_if.sv \
    ../../hdl/uthernet2/uthernet2_buf_psram.sv ../../hdl/uthernet2/uthernet2.sv \
    tb_uthernet2_ext.sv
./obj_dir/tb_uthernet2_ext | tee uthernet2_ext_run.log
grep -q "UTHERNET2 EXT RESULT: PASS" uthernet2_ext_run.log
