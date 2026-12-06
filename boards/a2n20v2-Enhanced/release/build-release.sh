#!/usr/bin/env bash
#
# build-release.sh — assemble the a2n20v2-Enhanced release bundle (.zip).
#
# Usage:
#   boards/a2n20v2-Enhanced/release/build-release.sh [MM-DD-YYYY]
#     MM-DD-YYYY  release date stamped into filenames and docs (default: today)
#
# Environment:
#   OUTDIR=<path>  where to write the bundle (default: <repo>/releases)
#   DRY_RUN=1      list what would be collected, write nothing
#
# What it produces (everything the two supported update paths need):
#
#   fpga/    <core>-<date>.fs   for openFPGALoader over USB JTAG
#            <core>-<date>.bin  for the card's own OSD "FPGA UPDATE" menu.
#                               Derived from the .fs by tools/fs2bin, which
#                               validates the result against the same checks
#                               firmware_host/fpgaupdate.c makes before it will
#                               write flash. Unfused boards have no JTAG, so
#                               for them this is the ONLY way to update the
#                               FPGA — a release shipping only .fs is unusable
#                               on that hardware.
#   mcu/     both firmware builds + the flashing tool
#   recovery/ both Stage 1 images (fused and unfused boards need different
#            ones; --install picks by eFuse state)
#   docs + .claude skills from release/bundle/, with @RELEASE_DATE@ substituted
#   SHA256SUMS over the whole tree
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
BOARD="$REPO/boards/a2n20v2-Enhanced"
RELSRC="$BOARD/release"
BL616="$BOARD/src/a2n20_bl616"

DATE="${1:-$(date +%m-%d-%Y)}"
if [[ ! "$DATE" =~ ^[0-9]{2}-[0-9]{2}-[0-9]{4}$ ]]; then
    echo "ERROR: date must be MM-DD-YYYY (got '$DATE')" >&2
    exit 2
fi

NAME="a2n20v2-enhanced-EXPERIMENTAL-$DATE"
OUTDIR="${OUTDIR:-$REPO/releases}"
STAGE="$OUTDIR/$NAME"
DRY_RUN="${DRY_RUN:-0}"

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Fail loudly on a missing input rather than shipping an incomplete bundle.
need() {
    [[ -f "$1" ]] || die "missing required input: $1${2:+
  $2}"
}

# --- Inputs -----------------------------------------------------------------

FS_BASE="$BOARD/impl/pnr/a2n20v2_enhanced.fs"
FS_FB="$BOARD/impl/pnr/a2n20v2_enhanced_fb.fs"
MCU_HOST="$BL616/firmware_host/build/build_out/a2n20_bl616_host_bl616.bin"
MCU_DEV="$BL616/firmware/build/build_out/a2n20_bl616_bl616.bin"
REC_FUSED="$BL616/recovery/bl616_fpga_partner_20kNano.bin"
REC_UNFUSED="$BL616/recovery/friend_20k_bl616.bin"
MCU_TOOL="$BL616/tools/a2n20-mcu-program"
FS2BIN="$REPO/tools/fs2bin"

step "Checking inputs"
need "$FS_BASE"    "build it: tools/build.sh a2n20v2-Enhanced"
need "$FS_FB"      "build it: tools/build.sh a2n20v2-Enhanced"
need "$MCU_HOST"   "build it in src/a2n20_bl616/firmware_host/"
need "$MCU_DEV"    "build it in src/a2n20_bl616/firmware/"
need "$REC_FUSED"  "see release/SOURCES.md"
need "$REC_UNFUSED" "see release/SOURCES.md"
need "$MCU_TOOL"
need "$FS2BIN"
need "$RELSRC/SOURCES.md"
need "$RELSRC/RELEASE-NOTES.md"
[[ -d "$RELSRC/bundle" ]] || die "missing bundle sources: $RELSRC/bundle"
say "  all inputs present"

if [[ "$DRY_RUN" == "1" ]]; then
    step "DRY_RUN — would build $NAME in $OUTDIR"
    exit 0
fi

# --- Stage ------------------------------------------------------------------

step "Staging $NAME"
rm -rf "$STAGE"
mkdir -p "$STAGE"/{fpga,mcu,recovery}

# Shipped names say FPGA or MCU on their face. Users copy these onto a USB
# stick, where they land in one flat list with no directories to disambiguate —
# and the OSD's FIRMWARE UPDATE and FPGA UPDATE pickers both filter on ".bin",
# so each menu shows the other's files too. The name is the only thing telling
# them apart at the moment of choosing.
#
# The OSD picker shows 36 characters of a filename, ".bin" included (see the
# check further down), so the kind words are short: FPGA / MCU, and the
# variants fb / base / host / dev. Longest name: a2n20v2_enh-FPGA-base-<date>.bin
# = 36. Board, kind, variant and date all stay on screen.

# FPGA: ship .fs as-is, and derive the .bin the OSD updater needs.
for pair in "a2n20v2_enh-FPGA-fb:$FS_FB" "a2n20v2_enh-FPGA-base:$FS_BASE"; do
    core="${pair%%:*}"
    src="${pair#*:}"
    cp "$src" "$STAGE/fpga/$core-$DATE.fs"
    say "  fpga/$core-$DATE.fs"
    python3 "$FS2BIN" -q "$STAGE/fpga/$core-$DATE.fs" "$STAGE/fpga/$core-$DATE.bin" \
        || die "fs2bin failed for $core — refusing to ship a release whose
  unfused boards cannot be updated"
    say "  fpga/$core-$DATE.bin (derived + validated)"
done

# MCU firmware + the tool that installs it.
cp "$MCU_HOST" "$STAGE/mcu/a2n20v2_enh-MCU-host-$DATE.bin"
cp "$MCU_DEV"  "$STAGE/mcu/a2n20v2_enh-MCU-dev-$DATE.bin"
cp "$MCU_TOOL" "$STAGE/mcu/a2n20-mcu-program"
chmod +x "$STAGE/mcu/a2n20-mcu-program"
say "  mcu/ (host, device, a2n20-mcu-program)"

# Both Stage 1 images: --install needs whichever matches the board's eFuse
# state, so shipping only one breaks half the hardware.
cp "$REC_FUSED" "$REC_UNFUSED" "$STAGE/recovery/"
cp "$RELSRC/SOURCES.md" "$STAGE/recovery/"
say "  recovery/ (fused + unfused Stage 1, SOURCES.md)"

# Docs and agent skills, with the release date substituted in.
(cd "$RELSRC/bundle" && find . -type f -print0 | while IFS= read -r -d '' f; do
    mkdir -p "$STAGE/$(dirname "$f")"
    sed "s/@RELEASE_DATE@/$DATE/g" "$f" > "$STAGE/$f"
done)
say "  docs + .claude/skills (@RELEASE_DATE@ -> $DATE)"

if grep -rq "@RELEASE_DATE@" "$STAGE" 2>/dev/null; then
    die "unsubstituted @RELEASE_DATE@ left in the staged bundle"
fi

# The OSD file picker is exactly where the user chooses between an FPGA core
# and an MCU firmware, so every shipped .bin must show in full there. Each
# picker row is a 38-column label (MENU_LABEL_LEN in menu.c) carrying the
# full filename, extension included, plus a 1-character "*" value and the
# space before it: 38 - 1 - 1 = 36 characters. (Before PR #72 the picker
# clipped any row with a value at 26 columns, which hid the date and variant.)
# Catch an over-long name here rather than on the Apple II.
PICKER_MAX=36
step "Checking names stay legible in the OSD picker ($PICKER_MAX chars incl. .bin)"
long=0
while IFS= read -r f; do
    b="$(basename "$f")"
    if [[ ${#b} -gt $PICKER_MAX ]]; then
        say "  NAME TOO LONG (${#b}): $b"
        long=1
    fi
done < <(find "$STAGE/fpga" "$STAGE/mcu" -type f -name '*.bin')
[[ "$long" == "0" ]] || die "shipped .bin names must be <= $PICKER_MAX chars, or the OSD
  FPGA UPDATE / FIRMWARE UPDATE pickers will hide part of the name the user
  needs in order to choose correctly"
say "  all .bin names fit"

# GitHub release page text: not part of the zip, written next to it.
COMMIT="$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unknown)"
# Flag source edits only: building rewrites tracked outputs (bitstreams, the
# build timestamp, MCU build_out), which says nothing about the source.
if ! git -C "$REPO" diff --quiet HEAD -- . ':!**/impl/**' ':!**/datetime.svh' \
        ':!**/build_out/**' 2>/dev/null; then
    COMMIT="$COMMIT (with uncommitted changes)"
fi
sed -e "s/@RELEASE_DATE@/$DATE/g" -e "s/@RELEASE_COMMIT@/$COMMIT/g" \
    "$RELSRC/RELEASE-NOTES.md" > "$OUTDIR/$NAME-RELEASE-NOTES.md"
grep -q "@RELEASE_" "$OUTDIR/$NAME-RELEASE-NOTES.md" && die "unsubstituted placeholder in release notes"
say "  $OUTDIR/$NAME-RELEASE-NOTES.md (commit $COMMIT)"

# --- Checksums and archive --------------------------------------------------

step "Generating SHA256SUMS"
(cd "$STAGE" && find . -type f ! -name SHA256SUMS | sort | xargs shasum -a 256 > SHA256SUMS)
say "  $(wc -l < "$STAGE/SHA256SUMS" | tr -d ' ') entries"

step "Creating archive"
(cd "$OUTDIR" && rm -f "$NAME.zip" && zip -qr "$NAME.zip" "$NAME")
say "  $OUTDIR/$NAME.zip"

step "Done"
say "  bundle:  $STAGE"
say "  archive: $OUTDIR/$NAME.zip"
say "  notes:   $OUTDIR/$NAME-RELEASE-NOTES.md"
say ""
say "Before publishing, verify on real hardware:"
say "  - a FUSED board: firmware installs at 0x40000 and boots"
say "  - an UNFUSED board: firmware installs at 0x0 and boots"
say "  - the OSD FPGA UPDATE path using fpga/*.bin (this is the only FPGA"
say "    update route unfused boards have, and the .bin is derived, not"
say "    toolchain-emitted — confirm it against a Gowin-built .bin too)"
