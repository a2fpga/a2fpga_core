#!/usr/bin/env bash
# vgc_gen SHR-on line-0 test. Needs Verilator 5 (interfaces + --timing).
set -euo pipefail
cd "$(dirname "$0")"
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
H=../../hdl
verilator --binary --timing -Wno-fatal --top-module tb_shr_line0 --Mdir "$out/obj" \
    "$H/memory/a2mem_if.sv" "$H/video/video_control_if.sv" "$H/video/pixel_stream_if.sv" \
    "${DUT:-$H/video/vgc_gen.sv}" tb_shr_line0.sv >"$out/build.log" 2>&1 \
    || { cat "$out/build.log"; exit 1; }
(cd "$out" && ./obj/Vtb_shr_line0)
