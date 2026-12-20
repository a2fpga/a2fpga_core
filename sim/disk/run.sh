#!/bin/sh
# HDD card benches (hdl/disk/hdd.sv). Requires Verilator; the firmware test
# also needs python3 with py65.
#   tb_hdd_block      write drain and read fill must move all 128 words of a
#                     block in place
#   tb_hdd_smartport  the SMARTPORT = 1 build: expansion ROM, 24-bit block
#                     numbers and sizes
#   test_hdd_sp_rom   the SmartPort firmware on an emulated 6502
set -e
cd "$(dirname "$0")"
SIM_DIR=$(pwd)
for tb in tb_hdd_block tb_hdd_smartport tb_hdd_late_ack; do
    verilator --binary --timing -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNSIGNED \
        -Wno-CASEINCOMPLETE -Wno-TIMESCALEMOD -Wno-fatal -j 4 \
        --top-module $tb -o $tb \
        ../../hdl/bus/a2bus_if.sv ../../hdl/slots/slot_if.sv ../../hdl/memory/mem_port_if.sv \
        ../../hdl/disk/drive_volume_if.sv ../../hdl/support/rom.v ../../hdl/disk/hdd.sv \
        $tb.sv
done
# hdd.sv's ROMs read their .hex relative to the working directory
(cd ../../hdl/disk && "$SIM_DIR/obj_dir/tb_hdd_block") | tee hdd_block_run.log
grep -q "HDD BLOCK RESULT: PASS" hdd_block_run.log
(cd ../../hdl/disk && "$SIM_DIR/obj_dir/tb_hdd_smartport") | tee hdd_smartport_run.log
grep -q "HDD SMARTPORT RESULT: PASS" hdd_smartport_run.log
(cd ../../hdl/disk && "$SIM_DIR/obj_dir/tb_hdd_late_ack") | tee hdd_late_ack_run.log
grep -q "HDD LATE ACK RESULT: PASS" hdd_late_ack_run.log
python3 test_hdd_sp_rom.py | tee hdd_sp_rom_run.log
grep -q "HDD SP ROM RESULT: PASS" hdd_sp_rom_run.log
