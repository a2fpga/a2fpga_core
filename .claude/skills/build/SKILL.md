---
name: build
description: Build (synthesize + place & route) an A2FPGA FPGA board with the Gowin gw_sh CLI and verify timing. Use when the user asks to build, synthesize, compile, run PnR, or generate a bitstream for a board (a2mega, a2n20v2, a2n20v2-Enhanced, a2p25; deprecated under boards/deprecated/: a2n20v2-GS, a2n9, a2n20v1).
---

# Build an A2FPGA board

Builds a board with the Gowin `gw_sh` CLI via the supported pipe method, then checks
the timing report. Wraps `tools/build.sh` (the single source of truth — humans run the
same script directly).

## Steps

1. **Determine the board.** If the user named one, use it. If not, ask which board
   (active: `a2mega`, `a2n20v2`, `a2n20v2-Enhanced`, `a2p25`; deprecated, under
   `boards/deprecated/` but found by name: `a2n20v2-GS`, `a2n9`, `a2n20v1`). See
   [docs/boards.md](../../../docs/boards.md). Do not guess.

2. **Run the build** from the repo root:
   ```bash
   tools/build.sh <board>        # full build: synthesis + place & route + bitstream
   tools/build.sh <board> syn    # synthesis only (faster sanity check)
   ```
   Builds take minutes — run in the background and wait for completion rather than
   polling. The script auto-discovers the board's `.gprj` (names don't always match the
   directory, e.g. `a2n20v2-Enhanced` → `a2n20v2_enhanced.gprj`; the a2mega has one
   project per SOM and needs `GPRJ=`).

3. **Report the timing result.** The script prints setup/hold violation counts and the
   bitstream path, and exits non-zero if violations are present or no bitstream was
   produced. A build is **clean** only when:
   - 0 setup-violated and 0 hold-violated endpoints, and
   - Actual Fmax ≥ Constraint for every clock (confirm in the report:
     `boards/<board>/impl/pnr/<proj>_tr_content.html`), and
   - TNS = 0.000 for every clock domain.

   If violations exist, say so plainly with the numbers — do **not** report success.

4. **Read the resource report** the script prints after the timing check (per-module
   LUT/REG/BSRAM, diffed against the committed `boards/<board>/impl/<proj>_resources.json`).
   Report any module delta it flags, and a BSRAM increase on a Tang Nano board is a
   finding, not noise (build those with `RESOURCE_FAIL=bsram`). A change that moves the
   numbers commits the regenerated snapshot with it. See docs/build_profiles.md.

## Notes

- Never invoke `gw_sh` with `-exit -e` or from `~/bin/` — only the pipe method (the script
  uses it). Toolchain setup: [docs/setup-gowin-cli.md](../../../docs/setup-gowin-cli.md).
- gw_sh default: GowinIDE.app on macOS; `gw_sh` on PATH or `/opt/gowin/IDE/bin/gw_sh` on Linux
  (the script also sets the Qt/Tcl env Gowin needs on Linux). Override with `GW_SH=/path/to/gw_sh`.
- GW5A (a2mega) PnR has run-to-run variance (placement reseeds every full-core build). A
  violation that appears on one roll is a marginal cone to fix structurally, not a reason to
  re-run until it passes. See [docs/gotchas.md](../../../docs/gotchas.md).
- a2mega SDCs carry a 0.5 ns setup margin (`set_clock_uncertainty`): "0 violations" means
  ≥ 0.5 ns of real margin on every path, and reported slack is real slack − 0.5 ns. Report
  the numbers as printed; do not suggest removing the margin to clear a violation.
- Power-cycling is a *flashing* concern (see the `flash` skill), not a build concern.
