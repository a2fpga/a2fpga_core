#!/usr/bin/env bash
# Old (single 32-bit array) vs new (byte lanes) sdpram32. Needs Icarus Verilog.
set -euo pipefail
cd "$(dirname "$0")"
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
iverilog -g2012 -o "$out/tb" tb_sdpram32.sv "${DUT:-../../hdl/support/sdpram32.sv}"
vvp "$out/tb"
