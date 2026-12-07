#!/usr/bin/env bash
#
# build.sh — Build an A2FPGA board with the Gowin gw_sh CLI and report timing.
#
# Usage:
#   tools/build.sh <board> [syn|all]
#     <board>  board directory under boards/ (e.g. a2mega, a2n20v2-Enhanced); the
#              deprecated boards under boards/deprecated/ are found by name too
#     stage    "all" (default: synthesis + place & route + bitstream) or
#              "syn" (synthesis only)
#
# Environment:
#   GW_SH     path to gw_sh (default: macOS GowinIDE.app, or gw_sh on PATH / /opt/gowin/IDE/bin/gw_sh on Linux)
#   GPRJ      project file name to use when a board dir has more than one
#             .gprj (e.g. GPRJ=a2n20v2_enhanced_dualrate.gprj); default is
#             the first one alphabetically
#   BUILD_TIMEOUT  wall-time cap in seconds (default 1800). A healthy full
#             build is ~15 min; a placer that runs past 30 min is thrashing
#             (region constraints have produced 9-HOUR runs) and gets
#             killed with a loud failure instead of eating the day.
#   BUILD_CPU_TIMEOUT  cap on gw_sh's own CPU seconds (default: none). PnR is
#             single-threaded, so CPU time is the fair measure of a roll when
#             several builds share the machine (tools/roll_farm.sh): under
#             contention a roll's wall time stretches to 2-3x its CPU time and a
#             wall cap kills seeds that would finish alone. Set this instead of
#             (or alongside) BUILD_TIMEOUT for contended runs; the wall cap still
#             applies, so raise it to match (the farm's -c does both).
#   DRY_RUN=1 print what would run without invoking gw_sh
#   BUILD_DATETIME  14-digit YYYYMMDDhhmmss stamp for hdl/datetime.svh (read by
#             the board's prebuild.tcl). The stamp reseeds placement, so setting
#             it reproduces a recorded roll; tools/roll_farm.sh sets one per roll.
#   RESOURCE_BASELINE  baseline for the per-module resource diff: a git ref,
#             a snapshot file, or "none" (default HEAD = the committed snapshot)
#   RESOURCE_FAIL  bsram|lut|reg — fail the build (exit 5) if that resource grew
#             at the device level versus the baseline (use bsram on the Tang Nanos)
#
# Notes:
#   - Uses the pipe method (the only supported way; never `gw_sh -exit -e`).
#   - Auto-discovers the board's .gprj (filenames don't always match the dir,
#     e.g. a2n20v2-GS uses a2n20v2_gs.gprj).
#   - See docs/setup-gowin-cli.md and tools/README.md for toolchain setup.
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"
if [[ -z "${GW_SH:-}" ]]; then
    case "$(uname -s)" in
        Darwin) GW_SH=/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh ;;
        *)      GW_SH="$(command -v gw_sh || echo /opt/gowin/IDE/bin/gw_sh)" ;;
    esac
fi

# Linux: gw_sh is a Qt app even headless. Without a platform it aborts ("no Qt
# platform plugin could be initialized"), and desktop session vars pull in
# system Qt plugins (ibus/accessibility) built against a different Qt than the
# one Gowin bundles ("Cannot mix incompatible Qt library"). Run it offscreen
# with those cleared. (Also: Gowin's bundled IDE/lib/libfreetype.so.6 must be
# moved aside on Ubuntu 24.04 — see docs/setup-gowin-cli.md.)
if [[ "$(uname -s)" == "Linux" ]]; then
    export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-offscreen}"
    unset QT_IM_MODULE QT_ACCESSIBILITY
    # Gowin's Linux gw_sh has a bogus compiled-in Tcl library path
    # (./tcl8.6.5/library), so script-defined commands such as `clock` (used by
    # prebuild.tcl) are missing. Point it at the copy Gowin bundles.
    gw_tcl_lib="$(dirname "$GW_SH")/../lib/tcl8.6"
    [[ -z "${TCL_LIBRARY:-}" && -f "$gw_tcl_lib/init.tcl" ]] && export TCL_LIBRARY="$gw_tcl_lib"
fi

board="${1:-}"
stage="${2:-all}"

if [[ -z "$board" ]]; then
    echo "Usage: tools/build.sh <board> [syn|all]"
    echo "Boards:"; (cd "$REPO/boards" && ls -d */ 2>/dev/null | tr -d '/' | grep -v '^deprecated$')
    echo "Deprecated:"; (cd "$REPO/boards/deprecated" 2>/dev/null && ls -d */ 2>/dev/null | tr -d '/')
    exit 2
fi

brel="boards/$board"
[[ -d "$REPO/$brel" ]] || brel="boards/deprecated/$board"
bdir="$REPO/$brel"
[[ -d "$bdir" ]] || { echo "No such board: '$board' (see boards/ and boards/deprecated/)"; exit 2; }

gprj="${GPRJ:-$(cd "$bdir" && ls *.gprj 2>/dev/null | head -1)}"
[[ -n "$gprj" ]] || { echo "No .gprj found in $bdir"; exit 2; }
[[ -f "$bdir/$gprj" ]] || { echo "No such project file: $bdir/$gprj"; exit 2; }
proj="${gprj%.gprj}"

case "$stage" in
    syn) run="run syn" ;;
    all) run="run all" ;;
    *)   echo "stage must be 'syn' or 'all' (got '$stage')"; exit 2 ;;
esac

echo ">> Board:   $board"
echo ">> Project: $gprj"
echo ">> Stage:   $stage"

if [[ "${DRY_RUN:-}" == "1" ]]; then
    echo "-- DRY RUN -- would run from $bdir:"
    echo "   printf 'open_project %s\\n%s\\nexit\\n' '$gprj' '$run' | '$GW_SH'"
    exit 0
fi

[[ -x "$GW_SH" ]] || {
    echo "gw_sh not found/executable at: $GW_SH"
    echo "Install Gowin and (macOS) run tools/gowin_cli_fix_macos.sh; or set GW_SH=/path/to/gw_sh."
    echo "See docs/setup-gowin-cli.md."
    exit 3
}

start_epoch="$(date +%s)"
buildlog="$(mktemp "${TMPDIR:-/tmp}/a2fpga_build.XXXXXX")"
# Per-project default guard. The 138B full core with the IIgs CPU-socket
# 65C816 (GS_SOCKET) routes a 2.86 MHz fabric clock into ~300 core flops;
# measured builds of that project take 21-41 minutes and finish clean
# (boards/a2mega/docs/gs_socket_65816_scoping.md §8b: five rolls, none
# pathological). Everything else keeps the 30-minute thrash guard.
default_timeout=1800
[[ "$proj" == "a2mega_138B" ]] && default_timeout=3600
BUILD_TIMEOUT="${BUILD_TIMEOUT:-$default_timeout}"

# Run gw_sh under a wall-time cap (macOS has no coreutils `timeout`).
CAFF=""
[[ "$(uname)" == "Darwin" ]] && command -v caffeinate >/dev/null && CAFF="caffeinate -i"
bdir_real="$(cd "$bdir" && pwd -P)"

# Kill a process and all its descendants (pgrep -P walk; bash 3.2 compatible).
kill_tree() {
    local p
    for p in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$p"; done
    kill "$1" 2>/dev/null
}
# gw_sh detaches from the subshell pipeline. Find (and kill) only the gw_sh whose
# working directory is THIS project — never every gw_sh on the machine, because
# tools/roll_farm.sh runs several builds side by side.
gw_sh_pids_in() {
    local dir="$1" pid cwd
    for pid in $(pgrep -x gw_sh 2>/dev/null); do
        if [[ -d "/proc/$pid" ]]; then
            cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null)"
        else
            cwd="$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
        fi
        [[ "$cwd" == "$dir" ]] && echo "$pid"
    done
}
kill_gw_sh_in() {
    local pid
    for pid in $(gw_sh_pids_in "$1"); do kill "$pid" 2>/dev/null; done
}
# Accumulated CPU seconds of the project's gw_sh process(es). `ps -o cputime`
# prints [[DD-]HH:]MM:SS[.ff] on both macOS and Linux.
gw_sh_cpu_in() {
    local pid t days=0 secs=0 total=0
    for pid in $(gw_sh_pids_in "$1"); do
        t="$(ps -o cputime= -p "$pid" 2>/dev/null | tr -d ' ')"; t="${t%%.*}"
        [[ -n "$t" ]] || continue
        if [[ "$t" == *-* ]]; then days="${t%%-*}"; t="${t#*-}"; else days=0; fi
        secs=0
        while [[ -n "$t" ]]; do
            secs=$(( secs * 60 + 10#${t%%:*} ))
            [[ "$t" == *:* ]] && t="${t#*:}" || t=""
        done
        total=$(( total + days * 86400 + secs ))
    done
    echo "$total"
}

( cd "$bdir" && printf 'open_project %s\n%s\nexit\n' "$gprj" "$run" | $CAFF "$GW_SH" ) | tee "$buildlog" &
build_pid=$!
(
    slept=0; cpu=0; why=""
    while kill -0 "$build_pid" 2>/dev/null; do
        if [[ $slept -ge $BUILD_TIMEOUT ]]; then
            cpu="$(gw_sh_cpu_in "$bdir_real")"
            why="BUILD_TIMEOUT: exceeded ${BUILD_TIMEOUT}s wall time (gw_sh CPU ${cpu}s) — killing gw_sh (placer thrash?)"; break
        fi
        if [[ -n "${BUILD_CPU_TIMEOUT:-}" ]]; then
            cpu="$(gw_sh_cpu_in "$bdir_real")"
            if [[ $cpu -ge $BUILD_CPU_TIMEOUT ]]; then
                why="BUILD_CPU_TIMEOUT: gw_sh used ${cpu}s CPU (cap ${BUILD_CPU_TIMEOUT}s, ${slept}s wall) — killing gw_sh (placer thrash?)"; break
            fi
        fi
        sleep 10; slept=$((slept+10))
    done
    if [[ -n "$why" ]] && kill -0 "$build_pid" 2>/dev/null; then
        echo "!! $why" | tee -a "$buildlog"
        kill_tree "$build_pid"
        kill_gw_sh_in "$bdir_real"
    fi
) &
watchdog_pid=$!
wait "$build_pid" 2>/dev/null
kill "$watchdog_pid" 2>/dev/null; wait "$watchdog_pid" 2>/dev/null

if grep -qE '^!! BUILD_(CPU_)?TIMEOUT' "$buildlog"; then
    echo
    if grep -q '^!! BUILD_CPU_TIMEOUT' "$buildlog"; then
        echo "!! Build KILLED after exceeding BUILD_CPU_TIMEOUT=${BUILD_CPU_TIMEOUT}s of gw_sh CPU time."
    else
        echo "!! Build KILLED after exceeding BUILD_TIMEOUT=${BUILD_TIMEOUT}s wall time."
        echo "   (If other builds shared the machine, compare the gw_sh CPU time above:"
        echo "    a roll starved by neighbours is not a thrashing placer — rerun it with"
        echo "    BUILD_CPU_TIMEOUT, or fewer rolls at once.)"
    fi
    echo "   A healthy full build is ~15 min. Do not just raise the timeout:"
    echo "   look for what made PnR pathological (e.g. GROUP/GRP_LOC region"
    echo "   constraints — see the note in boards/a2mega/hdl/a2mega.cst)."
    rm -f "$buildlog"
    exit 5
fi

# gw_sh exits 0 even when synthesis/PnR fail — detect ERROR lines ourselves.
if grep -qE '^ERROR' "$buildlog"; then
    echo
    echo "!! gw_sh reported errors — build FAILED (stale artifacts in impl/ do not count):"
    grep -E '^ERROR' "$buildlog" | head -5
    rm -f "$buildlog"
    exit 4
fi
rm -f "$buildlog"

# ---- Post-build timing check (required after place & route) ----
if [[ "$stage" == "all" ]]; then
    fs="$bdir/impl/pnr/${proj}.fs"
    tr="$bdir/impl/pnr/${proj}_tr_content.html"
    echo
    if [[ ! -f "$fs" ]]; then
        echo "!! No bitstream produced ($fs). Check the synthesis/PnR log for errors."
        exit 4
    fi
    # A pre-existing bitstream from an earlier build must not pass as success.
    # GNU stat first (BSD order breaks on Linux: GNU `stat -f %m <file>` is
    # filesystem mode, which "succeeds" with multi-line junk on stdout).
    fs_mtime="$(stat -c %Y "$fs" 2>/dev/null || stat -f %m "$fs" 2>/dev/null)"
    if [[ -n "$fs_mtime" && "$fs_mtime" -lt "$start_epoch" ]]; then
        echo "!! Bitstream is STALE (predates this build) — the run did not produce a new one."
        exit 4
    fi
    echo ">> Bitstream: $brel/impl/pnr/${proj}.fs"
    # ---- Resource accounting (per-module, diffed against the committed snapshot) ----
    # Runs BEFORE the timing verdict: a build that just failed timing is the one
    # whose module deltas you need to see. Writes boards/<board>/impl/<proj>_resources.json
    # (tracked) and prints the per-module deltas versus the snapshot in git.
    # RESOURCE_BASELINE=<ref|file|none> picks the baseline (default HEAD);
    # RESOURCE_FAIL=bsram|lut|reg makes a device-level increase of that resource
    # fail the build (exit 5, checked after the timing verdict). A board with no
    # BSRAM to spare should build with RESOURCE_FAIL=bsram.
    rr_args=( "$board" "$proj" --baseline "${RESOURCE_BASELINE:-HEAD}" )
    if [[ -n "${RESOURCE_FAIL:-}" ]]; then rr_args+=( --fail-on "$RESOURCE_FAIL" ); fi
    rr_rc=0
    python3 "$here/resource_report.py" "${rr_args[@]}" || rr_rc=$?
    if [[ "$rr_rc" != "0" && "$rr_rc" != "2" ]]; then
        echo "   (resource report unavailable: exit $rr_rc)"
    fi
    echo
    echo ">> Timing summary:"
    if [[ -f "$tr" ]]; then
        sv="$(grep -A1 "Setup Violated Endpoints" "$tr" | sed -E 's/<[^>]+>//g' | grep -Eo '[0-9]+' | head -1)"
        hv="$(grep -A1 "Hold Violated Endpoints"  "$tr" | sed -E 's/<[^>]+>//g' | grep -Eo '[0-9]+' | head -1)"
        echo "   Setup violations: ${sv:-?}    Hold violations: ${hv:-?}"
        echo "   Full report: $brel/impl/pnr/${proj}_tr_content.html"
        if [[ "${sv:-1}" != "0" || "${hv:-1}" != "0" ]]; then
            echo "   !! TIMING VIOLATIONS PRESENT — build is NOT clean. Inspect the report before using this bitstream."
            exit 4
        fi
        echo "   OK: 0 violations. (Confirm Fmax >= constraint for each clock in the report.)"
        # PSRAM/HyperRAM write pins (CK against DQ/RWDS): the analyzer cannot
        # relate output pins to each other, so an SDC that asks for the
        # per-pin reports gets this check as part of the gate (see
        # tools/hr_pin_check.py and the end of boards/a2mega/hdl/a2mega_138b.sdc).
        if grep -q 'get_ports {hr_ck hr_cs_n' "$tr"; then
            echo
            if ! python3 "$here/hr_pin_check.py" "$tr"; then
                echo "   !! PSRAM WRITE-PIN CHECK FAILED — build is NOT clean."
                exit 4
            fi
        fi
    else
        echo "   Timing report not found at $tr — verify the PnR step completed."
        exit 4
    fi
    if [[ "$rr_rc" == "2" ]]; then
        echo "!! RESOURCE REGRESSION (RESOURCE_FAIL=${RESOURCE_FAIL}) — see the per-module table above."
        exit 5
    fi
fi
