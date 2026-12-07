#!/bin/sh
# Assemble the card ROM with Merlin32 and install the hex into hdl/cardrom/.
#   MERLIN32      assembler binary. Default: merlin32/Merlin32 on PATH, else
#                 ~/data/bin/merlin32/Merlin32.
#   MERLIN32_DIR  macro library dir. Default: Homebrew's (macOS), else the
#                 Library/ dir next to the binary.
# (Shell aliases such as `m32` are not visible to scripts.)
if [ -z "$MERLIN32" ]; then
    MERLIN32="$(command -v merlin32 || command -v Merlin32)"
    [ -z "$MERLIN32" ] && [ -x "$HOME/data/bin/merlin32/Merlin32" ] && MERLIN32="$HOME/data/bin/merlin32/Merlin32"
fi
[ -n "$MERLIN32" ] || { echo "Merlin32 not found; set MERLIN32=/path/to/Merlin32"; exit 1; }
if [ -z "$MERLIN32_DIR" ]; then
    for d in /opt/homebrew/Cellar/merlin32/1.0/lib "$(dirname "$MERLIN32")/Library"; do
        [ -d "$d" ] && MERLIN32_DIR="$d" && break
    done
fi
# NOTE: CardROM is currently excised from a2n20v2-Enhanced (top.sv ties it off).
# cardrom.s targets Merlin32 1.0; 1.2+ also wants a TYP directive.
rm -f cardrom
"$MERLIN32" -V "${MERLIN32_DIR:-.}" cardrom.s
# Merlin32 exits 0 even on assembly errors, so check for real output.
[ -s cardrom ] || { echo "Merlin32 produced no output (see errors above)"; exit 1; }
python3 makehex.py cardrom 2048 > cardrom.hex
cp cardrom.hex ../../hdl/cardrom/
