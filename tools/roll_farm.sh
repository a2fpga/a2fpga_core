#!/usr/bin/env bash
#
# roll_farm.sh — run N placement rolls of one project IN PARALLEL and tabulate them.
#
# Gowin's placer and router are single-threaded (the PnR report's CPU time never
# exceeds its elapsed time), so one roll is never faster than ~20 min on the
# 138K die, but the no-skating rule needs three rolls of a final source and a
# placement campaign sweeps options and probe variants. Those rolls are
# independent, so they run side by side: each roll gets its own copy of the
# board directory (gw_sh writes impl/ inside the project), shares the repo's
# hdl/ tree read-only through a symlink, and is seeded with its own
# BUILD_DATETIME (prebuild.tcl honours the variable; the timestamp is what
# reseeds placement between rolls of identical source).
#
# Usage:
#   tools/roll_farm.sh <board> [-n ROLLS] [-j PARALLEL] [-g GPRJ] [-o DIR]
#                      [-s SEED[,SEED...]] [-t SECS] [-c SECS] [-k] [--dry-run]
#     -n ROLLS     rolls to run (default 3)
#     -j PARALLEL  concurrent rolls (default: min(ROLLS, 3)). Each roll is one
#                  core and ~1.6-2 GB, but the single-threaded routers contend
#                  for memory bandwidth, not cores: on the M1 Ultra (20 cores,
#                  64 GB) nine 138B full-core rolls at once each ran at about a
#                  third of their solo speed (CPU 12 min against 40 min wall;
#                  load average 11-12, RAM 18 GB), while three at once stayed
#                  near the solo time. Raise -j only with a measured machine.
#     -g GPRJ      project file (same as GPRJ=; default: first .gprj alphabetically)
#     -o DIR       farm directory (default $ROLL_FARM_DIR or $TMPDIR/a2fpga_rolls,
#                  then <proj>_<stamp>/ under it)
#     -s SEEDS     explicit BUILD_DATETIME seeds (14 digits each, comma-separated);
#                  reproduces a recorded roll; overrides -n
#     -t SECS      BUILD_TIMEOUT per roll: a WALL-clock cap (build.sh's default
#                  applies). Under contention wall time stretches well past CPU
#                  time, so a wall cap kills seeds that would finish alone.
#     -c SECS      BUILD_CPU_TIMEOUT per roll: a cap on gw_sh's own CPU seconds,
#                  the fair measure of a roll when rolls share the machine. With
#                  -c and no -t the wall cap is set to SECS x max(3, PARALLEL)
#                  so only the CPU cap decides. (The .rpt.txt "Total Time and
#                  Memory Usage" line records CPU vs elapsed for finished rolls.)
#     -k           keep the per-roll working copies (default: delete them after
#                  harvesting; results/ is always kept)
#     --dry-run    set up nothing, print the plan
#
# Environment: GW_SH (gw_sh path) and RESOURCE_BASELINE pass through to build.sh;
# the copies have no .git, so the resource diff defaults to --baseline none here.
#
# Output (<farm>/):
#   results/roll_N/      build.log, impl/pnr/<proj>.fs, .rpt.txt, _tr_content.html,
#                        meta.txt (seed, exit code, wall + PnR CPU time, sha256,
#                        source commit)
#   summary.txt          one row per roll + MIN row (tools/roll_timing.py --summary)
#   summary.json         the same digests as JSON
# Exit status: 0 when every roll passed build.sh's gate (0 setup + 0 hold), else 1.
#
# Nothing in the repo's boards/<board>/impl/ is touched: a roll you want to keep
# as the build of record is copied there by hand (impl/pnr/<proj>.fs is tracked).
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

board="${1:-}"
[[ -n "$board" && "$board" != -* ]] || {
    sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 2
}
shift

rolls=3
par=""
gprj="${GPRJ:-}"
farm=""
seeds=""
timeout_s="${BUILD_TIMEOUT:-}"
cpu_s="${BUILD_CPU_TIMEOUT:-}"
keep=0
dry=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -n) rolls="$2"; shift 2 ;;
        -j) par="$2"; shift 2 ;;
        -g) gprj="$2"; shift 2 ;;
        -o) farm="$2"; shift 2 ;;
        -s) seeds="$2"; shift 2 ;;
        -t) timeout_s="$2"; shift 2 ;;
        -c) cpu_s="$2"; shift 2 ;;
        -k) keep=1; shift ;;
        --dry-run) dry=1; shift ;;
        *) echo "unknown option: $1"; exit 2 ;;
    esac
done

brel="boards/$board"
[[ -d "$REPO/$brel" ]] || brel="boards/deprecated/$board"
bdir="$REPO/$brel"
[[ -d "$bdir" ]] || { echo "No such board: '$board'"; exit 2; }
[[ -n "$gprj" ]] || gprj="$(cd "$bdir" && ls *.gprj 2>/dev/null | head -1)"
[[ -f "$bdir/$gprj" ]] || { echo "No such project file: $bdir/$gprj"; exit 2; }
proj="${gprj%.gprj}"

# Seeds: explicit list, or farm start time + roll index (distinct, plausible stamps).
seed_list=()
if [[ -n "$seeds" ]]; then
    IFS=',' read -r -a seed_list <<< "$seeds"
    for s in "${seed_list[@]}"; do
        [[ "$s" =~ ^[0-9]{14}$ ]] || { echo "seed '$s' is not 14 digits (YYYYMMDDhhmmss)"; exit 2; }
    done
    rolls="${#seed_list[@]}"
else
    base="$(date +%s)"
    for ((i = 1; i <= rolls; i++)); do
        seed_list+=( "$(python3 -c "import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1])+int(sys.argv[2])).strftime('%Y%m%d%H%M%S'))" "$base" "$i")" )
    done
fi

# Parallelism default: three. Cores are not the limit (the M1 Ultra has 20);
# memory bandwidth between single-threaded routers is — see the -j note above.
# Measured 2026-11-28 by the a2mega 1.0a5 bring-up session on 138B full-core
# rolls: -j 9 = each roll at ~1/3 speed and 8 of 9 killed by a 3300 s wall cap.
if [[ -z "$par" ]]; then
    par=3
    (( par > rolls )) && par="$rolls"
fi
[[ "$rolls" =~ ^[0-9]+$ && "$rolls" -ge 1 ]] || { echo "-n must be a positive integer"; exit 2; }
[[ "$par" =~ ^[0-9]+$ && "$par" -ge 1 ]] || { echo "-j must be a positive integer"; exit 2; }
[[ -z "$timeout_s" || "$timeout_s" =~ ^[0-9]+$ ]] || { echo "-t must be seconds"; exit 2; }
[[ -z "$cpu_s" || "$cpu_s" =~ ^[0-9]+$ ]] || { echo "-c must be seconds"; exit 2; }
# A CPU cap without a wall cap: widen the wall cap so the CPU cap is the one that
# decides (under contention wall ~ CPU x contention; x3 at -j 3, more beyond).
if [[ -n "$cpu_s" && -z "$timeout_s" ]]; then
    mult=$(( par > 3 ? par : 3 )); timeout_s=$(( cpu_s * mult ))
fi

if [[ -z "$farm" ]]; then
    tmp="${TMPDIR:-/tmp}"; root="${ROLL_FARM_DIR:-${tmp%/}/a2fpga_rolls}"
    farm="$root/${proj}_$(date +%Y%m%d%H%M%S)"
fi

commit="$(git -C "$REPO" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)"
dirty=""; [[ -n "$(git -C "$REPO" status --porcelain -- hdl "$brel" 2>/dev/null)" ]] && dirty=" (+uncommitted changes)"
gw_sh="${GW_SH:-/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh}"

echo ">> Board:    $board   Project: $gprj"
echo ">> Source:   $commit$dirty"
echo ">> gw_sh:    $gw_sh"
echo ">> Rolls:    $rolls   Parallel: $par"
echo ">> Caps:     wall ${timeout_s:-build.sh default}${timeout_s:+s}   cpu ${cpu_s:-none}${cpu_s:+s}"
echo ">> Seeds:    ${seed_list[*]}"
echo ">> Farm dir: $farm"
if [[ "$dry" == 1 ]]; then echo "-- DRY RUN -- nothing set up"; exit 0; fi

[[ -x "$gw_sh" ]] || { echo "gw_sh not found/executable at: $gw_sh (set GW_SH=)"; exit 3; }
command -v rsync >/dev/null || { echo "rsync is required"; exit 3; }

mkdir -p "$farm/results"

# ---- Set up one sandbox per roll -------------------------------------------
# <farm>/roll_N/<brel>/  copy of the board dir minus generated impl/ output
#                        (impl/*.json process configs and impl/*/*.cfg stay)
# <farm>/roll_N/hdl      -> $REPO/hdl (read-only shared sources; the .gprj
#                        references them as ../../hdl)
# <farm>/roll_N/tools/   build.sh + resource_report.py (build.sh derives the
#                        repo root from its own location)
setup_roll() {
    local n="$1" r="$farm/roll_$1"
    mkdir -p "$r/$(dirname "$brel")" "$r/tools"
    rsync -a --delete \
        --exclude 'impl/pnr/*' --exclude 'impl/gwsynthesis/*' \
        --exclude 'impl/temp/*' --exclude 'impl/synthesize/*' \
        --include 'impl/pnr/*.cfg' --include 'impl/gwsynthesis/*.cfg' --include 'impl/synthesize/*.cfg' \
        "$bdir/" "$r/$brel/"
    ln -sfn "$REPO/hdl" "$r/hdl"
    # Sibling board directories the project borrows sources from (the a2p25
    # projects list ../a2mega/hdl/... files): link each one read-only.
    local sib
    for sib in $(/usr/bin/grep -o '"\.\./[A-Za-z0-9_-]*/' "$bdir/$gprj" | sort -u | tr -d '"' | cut -d/ -f2); do
        [ -d "$(dirname "$bdir")/$sib" ] && ln -sfn "$(dirname "$bdir")/$sib" "$r/$(dirname "$brel")/$sib"
    done
    cp "$REPO/tools/build.sh" "$REPO/tools/resource_report.py" "$REPO/tools/hr_pin_check.py" "$r/tools/"
}

run_roll() {
    local n="$1" seed="$2" r="$farm/roll_$1" t0 t1 rc
    t0="$(date +%s)"
    (
        export GPRJ="$gprj" BUILD_DATETIME="$seed" GW_SH="$gw_sh"
        export RESOURCE_BASELINE="${RESOURCE_BASELINE:-none}"
        [[ -n "$timeout_s" ]] && export BUILD_TIMEOUT="$timeout_s"
        [[ -n "$cpu_s" ]] && export BUILD_CPU_TIMEOUT="$cpu_s"
        "$r/tools/build.sh" "$board" all
    ) > "$r/build.log" 2>&1
    rc=$?
    t1="$(date +%s)"
    echo "$rc" > "$r/rc"
    echo "$(( t1 - t0 ))" > "$r/wall"
    echo "$(date '+%H:%M:%S') roll_$n done: exit $rc in $(( (t1 - t0) / 60 ))m$(( (t1 - t0) % 60 ))s (seed $seed)"
}

running() { jobs -rp | wc -l | tr -d ' '; }

echo
for ((i = 1; i <= rolls; i++)); do
    setup_roll "$i"
done

for ((i = 1; i <= rolls; i++)); do
    while [[ "$(running)" -ge "$par" ]]; do sleep 15; done
    echo "$(date '+%H:%M:%S') roll_$i start (seed ${seed_list[i-1]})"
    run_roll "$i" "${seed_list[i-1]}" &
    sleep 2
done
wait

# ---- Harvest ---------------------------------------------------------------
echo
fail=0
reports=()
for ((i = 1; i <= rolls; i++)); do
    r="$farm/roll_$i"; res="$farm/results/roll_$i"; pnr="$r/$brel/impl/pnr"
    mkdir -p "$res/impl/pnr"
    cp "$r/build.log" "$res/" 2>/dev/null
    for f in "$pnr/$proj.fs" "$pnr/$proj.rpt.txt" "$pnr/${proj}_tr_content.html" "$pnr/${proj}.tr.html"; do
        [[ -f "$f" ]] && cp "$f" "$res/impl/pnr/"
    done
    cp "$r/$brel/impl/${proj}_resources.json" "$res/impl/" 2>/dev/null
    rc="$(cat "$r/rc" 2>/dev/null || echo '?')"
    sha=""; [[ -f "$res/impl/pnr/$proj.fs" ]] && sha="$(shasum -a 256 "$res/impl/pnr/$proj.fs" | cut -c1-64)"
    pnr_time="$(grep -m1 'Total Time and Memory Usage' "$res/impl/pnr/$proj.rpt.txt" 2>/dev/null | sed 's/^ *//')"
    # PnR CPU seconds from "CPU time = 0h 19m 9s" (empty when the roll was killed)
    pnr_cpu="$(echo "$pnr_time" | sed -n 's/.*CPU time = \([0-9]*\)h \([0-9]*\)m \([0-9]*\)s.*/\1 \2 \3/p' | awk '{print $1*3600+$2*60+$3}')"
    # ...and the watchdog's own figure when it killed the roll
    [[ -z "$pnr_cpu" ]] && pnr_cpu="$(sed -n 's/^!! BUILD_CPU_TIMEOUT: gw_sh used \([0-9]*\)s CPU.*/\1/p; s/^!! BUILD_TIMEOUT: .*(gw_sh CPU \([0-9]*\)s).*/\1/p' "$res/build.log" 2>/dev/null | head -1)"
    {
        echo "board=$board"
        echo "project=$gprj"
        echo "seed=${seed_list[i-1]}"
        echo "source_commit=$commit$dirty"
        echo "gw_sh=$gw_sh"
        echo "exit_code=$rc"
        echo "wall_seconds=$(cat "$r/wall" 2>/dev/null)"
        echo "pnr_cpu_seconds=$pnr_cpu"
        echo "fs_sha256=$sha"
        echo "pnr=$pnr_time"
    } > "$res/meta.txt"
    [[ "$rc" == "0" ]] || fail=1
    [[ -f "$res/impl/pnr/${proj}_tr_content.html" ]] && reports+=( "$res/impl/pnr/${proj}_tr_content.html" )
    if [[ "$keep" == 0 ]]; then rm -rf "$r"; fi
done

{
    echo "# $board $gprj  source $commit$dirty  gw_sh $gw_sh"
    echo "# $(date '+%Y-%m-%d %H:%M:%S')  rolls=$rolls parallel=$par  caps: wall ${timeout_s:-default}${timeout_s:+s} cpu ${cpu_s:-none}${cpu_s:+s}"
    for ((i = 1; i <= rolls; i++)); do
        printf "# roll_%d seed %s exit %s wall %ss pnr_cpu %ss sha %s\n" "$i" "${seed_list[i-1]}" \
            "$(sed -n 's/^exit_code=//p' "$farm/results/roll_$i/meta.txt")" \
            "$(sed -n 's/^wall_seconds=//p' "$farm/results/roll_$i/meta.txt")" \
            "$(sed -n 's/^pnr_cpu_seconds=//p' "$farm/results/roll_$i/meta.txt")" \
            "$(sed -n 's/^fs_sha256=//p' "$farm/results/roll_$i/meta.txt" | cut -c1-8)"
    done
    if [[ ${#reports[@]} -gt 0 ]]; then
        python3 "$REPO/tools/roll_timing.py" --summary "${reports[@]}"
    else
        echo "no timing reports produced"
    fi
} | tee "$farm/summary.txt"
[[ ${#reports[@]} -gt 0 ]] && python3 "$REPO/tools/roll_timing.py" --json "${reports[@]}" > "$farm/summary.json"

echo
echo ">> Results: $farm/results/   Summary: $farm/summary.txt"
if [[ "$fail" == 1 ]]; then
    echo "!! At least one roll did not pass build.sh's gate (see results/roll_N/build.log)."
    exit 1
fi
echo ">> All $rolls rolls passed (0 setup / 0 hold). Check the MIN row against the durability margin."
exit 0
