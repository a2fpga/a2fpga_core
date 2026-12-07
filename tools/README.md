# Gowin FPGA Tools

## Documentation

- Gowin Software EDA IDE User Guide: https://eda.gowinsemi.cn/SUG100E.pdf
- Gowin Software Tcl Commands User Guide: https://eda.gowinsemi.cn/SUG1220E.pdf
- Gowin Software Quick Start Guide: https://eda.gowinsemi.cn/SUG918E.pdf

## Getting The Software

> **Note (11/2026):** the old `cdn.gowinsemi.com.cn` direct links are dead (404) and
> the official download page at gowinsemi.com now requires a login. The mirror host
> used by the AUR packages still serves direct downloads — verified working:

Education (No License Required):

- Linux V1.9.11.03 Education: https://eda.gowinsemi.cn/Gowin_V1.9.11.03_Education_Linux.tar.gz
  (sha256 `6fd392f7473b24d847b6f8ebdc7a185c591826ba35d8d0e517961030d446f9f7`,
  matching the AUR `gowin-eda-edu` package's pinned checksum — this is the build CI
  uses, see [docs/ci.md](../docs/ci.md))
- macOS V1.9.11.03 Education: https://eda.gowinsemi.cn/Gowin_V1.9.11.03Education_macOS.dmg
  (~687 MB; note the filename has **no underscore** before `Education`)
- Windows x64 V1.9.11.03 Education: https://eda.gowinsemi.cn/Gowin_V1.9.11.03_Education_x64_win.zip
  (~443 MB)

  All three verified HTTP 200 on 2026-11-20. The macOS `.app` launcher has an
  unquoted `cd` bug: if the installed bundle name contains spaces (e.g.
  `GowinIDE V1.9.11.03 Education.app`), edit `Contents/MacOS/gowinide` and change
  `cd $GOWIN_EDA_BIN_DIR` to `cd "$GOWIN_EDA_BIN_DIR"`, or it silently fails to launch.

Full Edition (Requires License and Registration with Gowin):

- Linux V1.9.12.04: https://eda.gowinsemi.cn/Gowin_V1.9.12.04_linux.tar.gz

For other versions, download from the
[Gowin EDA download page](https://www.gowinsemi.com/en/support/download_eda/)
(free registration required), Education section.

All parts currently used by A2FPGA boards should build with the education version.

## Build & Flash Helper Scripts (recommended)

Every full `tools/build.sh` run ends with `tools/resource_report.py`: the
per-module LUT/REG/BSRAM table, diffed against the snapshot committed in
`boards/<board>/impl/<proj>_resources.json`. `RESOURCE_FAIL=bsram` makes a
BSRAM increase fail the build; see docs/build_profiles.md.

Two scripts wrap the common workflows so you don't have to remember per-board details
(the `.gprj` filename, the openFPGALoader cable/board tag, the timing check). Run them
from the repo root:

```bash
tools/build.sh <board>          # synthesis + place & route + bitstream, then timing check
tools/build.sh <board> syn      # synthesis only
tools/flash.sh <board>          # program the bitstream to SPI flash (persistent)
tools/flash.sh <board> --sram   # load to volatile SRAM (lost on power-down)
```

`<board>` is a directory under `boards/` (e.g. `a2mega`, `a2n20v2-Enhanced`) or under
`boards/deprecated/` (found by name). Both scripts auto-discover the board's `.gprj`/bitstream,
so the directory-vs-filename mismatch (e.g. `a2n20v2-Enhanced` → `a2n20v2_enhanced.gprj`) is
handled for you; boards with several projects need `GPRJ=`. Use `DRY_RUN=1` to preview
the command without running it. `build.sh` reports timing violations and fails if the
build is not clean.

Claude Code users get the same workflows as the `/build` and `/flash` skills
(`.claude/skills/`). The manual `gw_sh` invocation is documented below for reference.

### Parallel rolls: `tools/roll_farm.sh`

Gowin's placer and router are **single-threaded** — in every PnR report the CPU
time is at or below the elapsed time (138B full core: 19 min CPU / 22 min wall,
1.6 GB peak) — so no machine makes one roll much faster. What is parallel is the
roll *count*: the no-skating rule wants three rolls of a final source, and a
placement campaign sweeps options and probe projects. `roll_farm.sh` runs those
side by side:

```bash
tools/roll_farm.sh a2mega -g a2mega_138B.gprj -n 3        # 3 rolls, 3 at once
tools/roll_farm.sh a2mega -g a2mega_138B.gprj -n 6 -c 2400   # 6 rolls, 3 at once,
                                                   # each capped at 40 min of gw_sh CPU
tools/roll_farm.sh a2mega -g a2mega_138B.gprj -s 20261128173258   # reproduce a seed
tools/roll_timing.py --summary results/roll_*/impl/pnr/*_tr_content.html  # re-tabulate
```

Each roll gets its own copy of the board directory under the farm dir (gw_sh writes
`impl/` inside the project), shares the repo's `hdl/` by symlink, and runs the same
`build.sh` with its own `BUILD_DATETIME` seed (the stamp in `datetime.svh` is what
reseeds placement; `prebuild.tcl` honours the variable). The harvest leaves
`results/roll_N/` (bitstream, `.rpt.txt`, timing report, `build.log`, `meta.txt` with
seed / exit code / wall time / sha256 / source commit) and `summary.txt`: one row per
roll with the worst setup/hold slack per clock and a **MIN** row across rolls — the
durability margin the no-skating rule asks for. The repo's own
`boards/<board>/impl/` is never written: copy the roll you adopt as the build of
record there by hand (the `.fs` and `_resources.json` are tracked).

**How many at once.** Three is the default (`-j 3`), and cores are not the reason.
Measured 2026-11-28 on the M1 Ultra (20 cores, 64 GB) with 138B full-core rolls
(the `a2mega_138B.gprj` PSRAM-spine accelerator core, 25 min wall / 21 min CPU alone): nine at once
put each router at about a third of a core's progress (the one that finished: 11m43
CPU against 39m40 wall; load average 11–12, RAM 18 GB of 64), and eight of nine were
killed by a 3300 s wall cap in routing phase 1. The single-threaded routers contend
for memory bandwidth and cache, not CPUs. Three at once stayed near the solo time.
Raise `-j` only after measuring the machine, and read `pnr_cpu_seconds` next to
`wall_seconds` in `meta.txt` before calling a slow roll a thrashing placer.

**Wall cap vs CPU cap.** `-t` is `BUILD_TIMEOUT`, a wall-clock cap: under contention
it kills seeds that would finish alone. `-c` is `BUILD_CPU_TIMEOUT`, a cap on gw_sh's
own CPU seconds (the watchdog reads `ps -o cputime` of the gw_sh whose cwd is the
roll's project), which is the fair measure when rolls share the machine. With `-c`
and no `-t` the wall cap is widened to SECS × max(3, `-j`) so only the CPU cap
decides. Both are also plain `build.sh` environment variables.

`build.sh`'s thrash watchdog kills only the gw_sh whose working directory is its own
project (by cwd, not by name), so a timed-out roll does not take its neighbours down.
The same script runs unchanged on a self-hosted runner or a rented box; the
constraint there is Gowin's node-locked licence, not cores (see docs/ci.md).

## Command Line Synthesis with gw_sh

The Gowin EDA includes a Tcl-based command line tool called `gw_sh` that can be used to run synthesis and place & route without opening the GUI.

### Location

**macOS:**
```
/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh
```

**Windows:**
```
C:\Gowin\Gowin_V1.9.9\IDE\bin\gw_sh.exe
```

**Linux:**
```
/opt/gowin/IDE/bin/gw_sh
```

### macOS Setup

On macOS, the Gowin IDE binaries need their dynamic-link references fixed
before the command line tools will run. There are two options:

**CLI builds only (recommended, no sudo):** If you only need command line
synthesis/place & route with `gw_sh`, run:
```
tools/gowin_cli_fix_macos.sh
```
This patches just the command-line/engine binaries (`gw_sh`,
`GowinSynthesis`, etc.) to use the libraries bundled in `IDE/lib`. It
requires no `sudo` (the installed app is owned by your user), is safe to
re-run, and is idempotent — if it reports "nothing to fix", a newer Gowin
build has resolved this upstream and the script is no longer needed. Pass
a custom IDE path as the first argument if Gowin is not in the default
`/Applications/GowinIDE.app` location.

**Building with the Education edition (the CI toolchain) on macOS:** the
Education `.app` has the same broken CLI links; fix it once by passing its
IDE directory, then point `build.sh` at its `gw_sh`:
```bash
tools/gowin_cli_fix_macos.sh "/Applications/GowinIDE V1.9.11.03 Education.app/Contents/Resources/Gowin_EDA/IDE"
GW_SH="/Applications/GowinIDE V1.9.11.03 Education.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh" tools/build.sh a2p25
```
This is how to reproduce a GitHub Actions result locally — CI pins exactly
this version (see [docs/ci.md](../docs/ci.md)). Note that the Education
synthesizer writes an **encrypted** netlist (`impl/gwsynthesis/*.vg` is a
`pragma protect` block), so synthesis-generated instance names cannot be read
from it; constraints must name instances the HDL names itself.

**Full GUI install:** To also use the Gowin IDE GUI (and remove the
Gatekeeper quarantine), apply the complete fixer at install time:
```
gowin_eda_mac_fixer.sh
```
This additionally strips quarantine (needs `sudo`) and fixes the GUI/help
binaries. See the script header for usage.

### Running Synthesis

To run synthesis only:
```bash
cd boards/<board>
echo 'open_project <board>.gprj
run syn
exit' | /Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh
```

Example for a2mega:
```bash
cd boards/a2mega
echo 'open_project a2mega.gprj
run syn
exit' | /Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh
```

### Running Full Build (Synthesis + Place & Route)

To run the complete build flow including bitstream generation:
```bash
cd boards/<board>
echo 'open_project <board>.gprj
run all
exit' | /Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh
```

### Key Tcl Commands

| Command | Description |
|---------|-------------|
| `open_project <file.gprj>` | Opens a Gowin project file |
| `run syn` | Runs synthesis only |
| `run pnr` | Runs place & route only (requires prior synthesis) |
| `run all` | Runs full flow: synthesis + place & route |
| `exit` | Exits gw_sh |

### Output Files

After synthesis (`impl/gwsynthesis/`):
- `<board>.vg` - Synthesized netlist
- `<board>.log` - Full synthesis log with warnings/errors
- `<board>_syn.rpt.html` - Synthesis report
- `<board>_syn_resource.html` - Detailed resource breakdown

After place & route (`impl/pnr/`):
- `<board>.fs` - Bitstream file for programming
- `<board>.rpt.txt` - **Comprehensive text report** with resource usage, I/O banks, clocks, and pinout
- `<board>.rpt.html` - Place & route report (HTML version)
- `<board>.log` - P&R log
- `<board>.power.html` - Power analysis report
- `<board>.pin.html` - Pin assignment details
- `<board>.tr.html` / `<board>_tr_content.html` - Timing reports

**Tip:** The `.rpt.txt` file is particularly useful for quick command-line review of resource utilization.

### Checking Timing Results (Important!)

After place & route, **always check the timing report for violations**. The detailed timing analysis is in `impl/pnr/<board>_tr_content.html`.

Key sections to review in the timing report:

1. **Timing Summaries** - Look for:
   - `Numbers of Setup Violated Endpoints` - must be 0
   - `Numbers of Hold Violated Endpoints` - must be 0

2. **Max Frequency Summary** - Shows actual vs. constrained frequency:
   ```
   Clock Name    | Constraint    | Actual Fmax
   clk_logic     | 54.000(MHz)   | 69.279(MHz)   <- Good: Fmax > Constraint
   ```
   If Actual Fmax is less than Constraint, timing is violated.

3. **Total Negative Slack (TNS)** - Should be 0.000 for all clocks. Any negative value indicates timing violations.

Example: checking for violations from command line:
```bash
# Look for violation counts and frequency summary
grep -E "Violated|Fmax" boards/<board>/impl/pnr/<board>_tr_content.html | head -20
```

A healthy timing report shows:
- Zero violated endpoints (setup and hold)
- Actual Fmax >= Constraint for all clocks
- TNS of 0.000 for all clock domains

### Using a Tcl Script

For more complex builds, create a Tcl script file:
```tcl
# build.tcl
open_project a2mega.gprj
run all
exit
```

Then run it:
```bash
/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE/bin/gw_sh build.tcl
```

### Notes

- The project's `prebuild.tcl` script (if present) runs automatically when opening the project, generating files like `boards/<board>/hdl/datetime.svh` with build timestamps.
- Warnings about OpenGL/Chromium on macOS can be safely ignored for command line builds.
- For the full Tcl command reference, see the Gowin Software Tcl Commands User Guide (SUG1220E.pdf).



