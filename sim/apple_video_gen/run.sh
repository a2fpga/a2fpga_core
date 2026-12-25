#!/usr/bin/env bash
# apple_video_gen mode-latch test. Needs Verilator 5 (interfaces + --timing).
set -euo pipefail
cd "$(dirname "$0")"
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
H=../../hdl
cp "$H/video/video.hex" "$out/"
for per_line in 1 0; do
    verilator --binary --timing -Wno-fatal --top-module tb_mode_latch -GPER_LINE="1'b$per_line" \
        --Mdir "$out/obj$per_line" \
        "$H/memory/a2mem_if.sv" "$H/video/video_control_if.sv" "$H/video/pixel_stream_if.sv" \
        "${DUT:-$H/video/apple_video_gen.sv}" tb_mode_latch.sv >"$out/build.log" 2>&1 \
        || { cat "$out/build.log"; exit 1; }
    (cd "$out" && "./obj$per_line/Vtb_mode_latch")
done
