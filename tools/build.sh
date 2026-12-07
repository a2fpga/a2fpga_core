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
#   DRY_RUN=1 print what would run without invoking gw_sh
#
# Notes:
#   - Uses the pipe method (the only supported way; never `gw_sh -exit -e`).
#   - Auto-discovers the board's .gprj (filenames don't always match the dir,
#     e.g. a2n20v2-Enhanced uses a2n20v2_enhanced.gprj).
#   - See docs/setup-gowin-cli.md and tools/README.md for toolchain setup.
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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
( cd "$bdir" && printf 'open_project %s\n%s\nexit\n' "$gprj" "$run" | "$GW_SH" ) | tee "$buildlog"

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
    # GNU stat first: on Linux `stat -f` means "filesystem status" and succeeds
    # with junk output, so the BSD form must only be the fallback (macOS).
    fs_mtime="$(stat -c %Y "$fs" 2>/dev/null || stat -f %m "$fs" 2>/dev/null)"
    if [[ -n "$fs_mtime" && "$fs_mtime" -lt "$start_epoch" ]]; then
        echo "!! Bitstream is STALE (predates this build) — the run did not produce a new one."
        exit 4
    fi
    echo ">> Bitstream: $brel/impl/pnr/${proj}.fs"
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
    else
        echo "   Timing report not found at $tr — verify the PnR step completed."
        exit 4
    fi
fi
