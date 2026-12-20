#!/bin/sh
# Lockstep check for timing refactors of hdl/hyperram/hyperram_ctrl.sv.
#
#   boards/a2p25/tests/hr_shadow.sh <git-rev> [quick]
#
# Builds the controller from <git-rev> as hyperram_ctrl_old beside the working
# tree's controller in the HyperBus and Xccela benches, feeds both the same
# requests and the same device response, and compares every output and the
# pad drive at every 2.3 ns phase step. A cycle-identical change must report
# "mismatches=0" on every line; the benches' own PASS lines must stay too.
# Also runs one forced condition the device models never produce: the RWDS
# latency sample held low, which drives the 2x-latency read fallback (the
# bench's data checks are expected to FAIL there; only the lockstep counts).
# Needs what `make hyperram` needs (iverilog, the Infineon model, Gowin simlib).
# Env: SEED, NTRANS, GOWIN_SIMLIB. Results: temp/hr_shadow/result.txt
T=$(cd "$(dirname "$0")" && pwd); cd "$T" || exit 1
[ -n "$1" ] || { echo "usage: $0 <git-rev> [quick]"; exit 2; }
S=$T/temp/hr_shadow; mkdir -p "$S"
python3 hr_shadow_gen.py "$1" "$S" > /dev/null || exit 1
SIM=${GOWIN_SIMLIB:-/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/simlib/gw5a/prim_sim.v}
RTL="../../../hdl/hyperram/hyperram_ctrl.sv ../../../hdl/hyperram/hyperram_phy_gw5a.sv $S/hyperram_ctrl_old.sv"
make temp/hyperram/s27kl0642_patched.v >/dev/null 2>&1; PM=temp/hyperram/s27kl0642_patched.v
[ -f $PM ] || { echo "HyperRAM model missing (see hyperram.mk)"; exit 1; }
F="-g2012 -Wno-timescale -Wno-implicit-dimensions"
out=$S/result.txt; : > $out
run() { # name vvp dlys extra
  for d in $3; do
    vvp -n $2 +BOARD_DLY_PS=$d +SEED=${SEED:-1} +NTRANS=${NTRANS:-450} $4 > $S/$1_$d.log 2>&1
    echo "$1 dly=$d: $(grep -E '_CTRL (PASS|FAIL)' $S/$1_$d.log | tail -1 | cut -c1-40) | $(grep 'SHADOW checks' $S/$1_$d.log | tail -1)" >> $out
  done
}
cc() { iverilog $F "$@" 2>&1 | grep -v 'Timing checks' | grep -i error; }
HD="0 1000 2000 3000 4000"; XD="0 2000 4000"
[ "$2" = quick ] && { HD="0 3000"; XD="2000"; }
for rt in 0 1; do
  cc -Ptest_hyperram_ctrl.HS_RETIME=$rt -s test_hyperram_ctrl -o $S/h$rt.vvp $SIM $RTL $PM test_hyperram_harness.sv $S/test_hyperram_ctrl_sh.sv
  run hb_rt$rt $S/h$rt.vvp "$HD"
  run hb_latsmp0_rt$rt $S/h$rt.vvp "0" +SH_LATSMP0
  cc -Ptest_hyperram_ctrl.PROTOCOL=2 -Ptest_hyperram_ctrl.HS_RETIME=$rt -s test_hyperram_ctrl -o $S/ha$rt.vvp $SIM $RTL $PM test_hyperram_harness.sv $S/test_hyperram_ctrl_sh.sv
  run hbauto_rt$rt $S/ha$rt.vvp "$XD"
  for p in 1 2; do
    cc -DXCCELA_DEVICE -Ptest_xccela_ctrl.PROTOCOL=$p -Ptest_xccela_ctrl.HS_RETIME=$rt -s test_xccela_ctrl -o $S/x$p$rt.vvp $SIM $RTL sim_models/aps6408l_model.sv test_hyperram_harness.sv $S/test_xccela_ctrl_sh.sv
    run xc_p${p}_rt$rt $S/x$p$rt.vvp "$XD"
  done
  run xccold_rt$rt $S/x2$rt.vvp "$XD" +XC_COLD
done
cc -DXCCELA_DEVICE -Ptest_xccela_ctrl.CK_MODE=1 -s test_xccela_ctrl -o $S/xck.vvp $SIM $RTL sim_models/aps6408l_model.sv test_hyperram_harness.sv $S/test_xccela_ctrl_sh.sv
run xc_ck1 $S/xck.vvp "$XD"
cat $out
bad=$(grep -c -v 'mismatches=0' $out)
[ "$bad" = 0 ] && echo "HR_SHADOW PASS ($(grep -c . $out) runs, 0 mismatches)" || { echo "HR_SHADOW FAIL ($bad runs with mismatches or no result)"; exit 1; }
