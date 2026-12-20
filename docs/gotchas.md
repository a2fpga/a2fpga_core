# Gotchas & Hard-Won Lessons

> Status (2026-12-15): current (2026-11-13: two Gowin synthesis entries; 2026-12-15: two for V1.9.12.04-1; 2026-11-30: the OSD is the video bank, and what an MCU write stream costs a shared memory). The Ensoniq-on-DDR3 entry below was rewritten; everything
> else was reviewed against the code in the 2026-10 audit and stands.

Non-obvious traps that have each cost real debugging time. Read the relevant section before
working in these areas. **When you discover a new one, add it here** — that's the whole point.

> Many of these were captured from debugging sessions. They reflect what was true when
> written; if one names a file/line/parameter, confirm it still matches current code before
> relying on it.

## Don't-touch list

- **`hdl/sdram/sdram.sv` — do not modify.** The SDRAM controller is load-bearing and timing-tuned.
- **`FB_READ_BURST_WORDS` must be `2`.** A value of `4` deadlocks the SDRAM.

## Gowin synthesis quirks

- **GW2AR supports distributed RAM; GW5AT does NOT** (GW5AT emits warnings and falls back to FFs).
- `(* syn_preserve=1 *)` prevents register merging **and** distributed-RAM inference.
- **Registered BSRAM reads are required:** `always @(posedge clk) x <= mem[addr];`
- **Byte-enabled RAM: use one 8-bit array per lane.** Gowin V1.9.12.04-1 does not infer block
  RAM from a single `reg [31:0] mem[]` with four per-byte `if (be[i]) mem[a][…] <= …` writes when
  the byte enables are one-hot by construction (`4'(1 << addr[1:0])`): GW2AR synthesis stops with
  `ERROR (IF0008) : The number(32768) of DFF used to infer "mem" exceeds the resource limit`.
  V1.9.11.03 Education accepts the same source, and so does V1.9.12.04-1 when the enables are
  independent, so a test of the RAM by itself passes. `syn_ramstyle = "block_ram"` does not help.
  `hdl/support/sdpram32.sv` has been four byte lanes since 2026-12-15 (same behaviour, checked by
  `sim/sdpram32/run.sh`; same BSRAM count on both versions).
- **Derive every output clock of one PLL from the PLL's input in the SDC.** V1.9.12.04-1 adds the
  PLL delay to generated clocks (3.6 ns fast corner on the GW2AR `CLKOUT`; V1.9.11.03 Education
  and V1.9.12.01 used 0), but a `CLKOUTD` clock written with `-source` = the `CLKOUT` pin gets
  none. The two then look 3.6 ns apart and every roll of a2n20v2 and a2n20v2-Enhanced reported
  755 hold violations on `clk_pixel` → `clk_logic` paths. Both SDCs now derive `clk_pixel` from
  the `clk` port, as `clk_logic` already was: same frequency, every path still analysed, slacks
  unchanged on Education. A hold count that is identical on every roll is the sign of a
  constraint problem, not of placement. `a2n20v2_enhanced_dualrate.sdc` keeps the old form; its
  `clk_logic`/`clk_pixel` crossings are false paths and it closed on V1.9.12.04-1.
- **Wire declarations inside named `generate` blocks:** Gowin creates *local implicit* wires
  if the module-level wires aren't declared **before** the generate block. Declare SSP/RGB
  wires before the generate scope.
- **Module boundaries do NOT stop cross-module constant propagation on GW5AT.**
  `syn_dont_touch` / `syn_preserve` keep registers but not their D inputs. For CDC modules,
  use explicit wire ports (not interfaces) as defense-in-depth.
- **`$clog2(1) == 0`** → zero-width register. Avoid parameter values that produce this
  (e.g. `GAP_CYCLES = 1`).
- **A register whose D input is constant is NOT removed, and nothing behind it is pruned**
  (GowinSynthesis V1.9.12, GW5A). Feature logic that an unreachable FSM state would enable, or a
  mode flop that only ever loads a parameter-derived 0, stays in the netlist at full size. Tie the
  feature off at a *wire* from a parameter (`wire x_xc = XC_EN && x_xc_r;`, `if (XC_EN) begin …
  end` around the dead states) so synthesis sees the constant combinationally. Found 2026-11-13 in
  `hdl/hyperram/hyperram_ctrl.sv`: the PROTOCOL 0 a2p25 full core carried the whole Xccela /
  device-detect layer (+390 LUT in a 97 % CLS design) until the selects were gated at wires.
- **Closing a cone in a small test project does not close it in the full core.** The a2p25
  full core runs at 96–97 % CLS; a one-clk_mem-period clk→clk_mem path that had +0.5 ns in
  `a2p25_psram_test` missed by 0.8 ns in `a2p25.gprj` (2026-11-05 → 11-13). Any change
  to a shared module on a knife-edge clock needs the full-core rebuild before it is called closed
  (see `boards/a2p25/docs/MODERNIZATION_PLAN.md` §8).
- **A new `.gprj` that instantiates the GW5A SERDES PHY fails PnR with `ERROR (CM2031): csr file
  should be specified`** unless the generated IP's `.csr` sidecar is registered in the project's
  `.gprj.user` (`<ResultFile ResultFileType="RES.serdes.csr" ResultFilePath="hdl/gowin/<die>/
  dp_serdes/dp_serdes.csr"/>`). `*.user` is gitignored, so the SERDES projects' `.gprj.user`
  files are force-tracked (`git add -f`); when cloning a project (a variant, a probe),
  copy the parent's `.gprj.user` with the output names substituted and force-add it. gw_sh
  rewrites the file with a minimal one on every run, which is how the entry gets lost
  (a2mega 1.0a5 variants, 2026-11-27).

## Interface / array traps

- **Interface array direction mismatch:** a `[N-1:0]` (descending) declaration connected to a
  module port declared `[0:N-1]` (ascending) **reverses all indices**. Symptom: CDC instances
  wired to the wrong-port signals. Fix: match directions at both declaration and port.

## Clock-domain-crossing (CDC)

- On the **GW5AT**, the gray-code `async_fifo` corrupted data crossing 54 MHz → 74.25 MHz
  (rippling band in TEXT40 mode). Fix used: **toggle-based CDC handshake** instead of the
  async FIFO for the affected ports.
- For CDC "pending" flags, set them from the client signals **directly**, not from registered
  copies (registered copies introduced pixel noise).
- The split-clock SDRAM design (108 MHz SDRAM / 54 MHz logic) is bridged by a CDC module; in
  Gowin SDC, `set_false_path` was the only reliable timing constraint (multicycle was broken,
  max_delay marginal).

## Video pipeline

- **DP packer `SCHED_ROM=1` needs `SCHED_HEX` for the resolution; the module default is the
  720p schedule.** A 1080p stream walked with the 720p ROM trains the link perfectly (CR/EQ
  done, symbol-error counters 0, `D:2E`) and the sink reports **no valid stream** (DPCD 0x205
  bit 0 clear, telemetry `K:02`): black screen with every link indicator green. The a2mega
  `dp_test` benches carried this from 2026-09-03 (switched to the ROM "like the core" without
  the hex) to 2026-11-27; the shipping cores always named it. The `.hex` must also be listed in
  the `.gprj` (`file.other`). Symptom key: link up + `K:02` = stream content, not the link.

- **`vgc_gen` `active` must be COMBINATIONAL.** A registered `active` creates a phase mismatch
  with `framebuffer_writer`'s pixel-tick sampling.
- **`apple_video_gen` `active` may be REGISTERED** (fetch runs concurrently) — but it must not
  have a default clear at the top of the always block.
- **VGC path needs `GAP_CYCLES >= 2`** (DDR3 write-group pending needs a 1-cycle gap).

## DDR3 (a2mega) specifics

- **Power-cycle between flashes.** Reprogramming without a power cycle can fail DDR3 init,
  producing a black screen that looks like a logic bug but isn't.
- **PnR variance is real, but re-running is not closure.** Identical source reseeds placement
  every full-core build (`datetime.svh`), and marginal paths swing by ±0.5 ns between rolls.
  A path that passes on one roll and fails on the next is a future heisenbug: fix the cone
  structurally (register the compare, pre-compute the flag one cycle early, split the mux,
  replicate the fanout), never by re-rolling or by loosening the SDC. The deterministic
  `a2mega_dp_test` project is the gate for every DP-core change; the full core is rolled
  three times on the final source (`tools/roll_farm.sh` runs the rolls in parallel and
  prints the per-clock minimum margin across them; PnR is single-threaded, so rolls side by
  side are the only build-time lever — but only about three 138B rolls at once on the M1
  Ultra: nine at once ran at a third speed each and a wall-time cap killed them, so cap
  contended rolls by CPU time (`-c`), not wall time). Method and case history:
  `boards/a2mega/docs/timing_round2.md`.
- **a2mega SDCs carry a 0.5 ns setup margin** (`set_clock_uncertainty 0.5 -setup` on clk100,
  clk_sym, clk_pix and clk_logic, in all five a2mega SDCs since 2026-09-05). "0 setup
  violations" therefore means every path has at least 0.5 ns of *real* margin, and the
  reported slack is the real slack minus 0.5 (a reported +0.01 is a real +0.51). This is a
  stricter target, not an exception: the timing-driven placer finds the margin when asked
  (builds with a clock tightened by 1 ns closed clean on the 138B). Do not remove or reduce
  it to "fix" a violation; if the number is ever changed, record it in the timing log.
- Two distinct display-defect classes have been seen — *slow/stale updates* (port contention,
  fixed with wide 128-bit writes + write port priority) vs. *moving distortion* (timing margin
  at 432 MHz). Diagnose which class before chasing a fix.

## GW5A BSRAM inference (a2mega)

- **One address per BSRAM port.** An inferred dual-port array where one port uses a
  *different* address for writes vs. reads (e.g. `if (wr) mem[waddr] <= d; else q <= mem[raddr];`)
  needs a third address port, cannot map to a physical DPB, and — since GW5A has **no
  distributed RAM** (`WARN IF0005`) — silently explodes into LUTs/FFs (hundreds of thousands of
  LUTs; synthesis then grinds for tens of minutes before `ERROR RP0006`). Mux the address by
  direction instead. Two R/W ports with one address each (the `hdd.sv`/`uthernet2.sv` pattern)
  infer fine.
- **The GW5AT-60 has 118 BSRAMs and the a2mega uses nearly all of them** (107/118 in the
  2026-10 build). Any new BSRAM must reclaim one first. The Ensoniq 64 KB wavetable (32 BSRAMs)
  **did** move to DDR3, but not by pointing the baseline DOC at a memory port: the DOC has a
  hard ~838 ns per-fetch deadline (a missed fetch is audible) and DDR3 tail latency (burst queue
  + refresh + CDC) misses it, which is why the first attempts failed. What shipped (2026-08-04,
  hardware-verified) is the **pipelined DOC** (`hdl/sound/doc5503_pipelined.sv`): each
  oscillator's fetch is issued during its service slot and consumed at its next one, so the
  deadline becomes the ~3.35 µs service period. The same module runs on the a2p25's HyperRAM
  with a fetch cache in front and the DOC port at the arbiter's top priority. Design and
  history: `boards/a2mega/docs/ensoniq_ddr3_pipelined_design.md`; the differential proof:
  `sim/doc5503/`. The rest of the a2mega's BSRAM spend (CDC FIFOs, line-buffer lead, disk
  buffers) is still deliberate latency insulation against DDR3 variance.
- **Do NOT convert `ddr3_port_cdc`'s FIFOs to registers to save BSRAM.** GW5A has no
  distributed RAM, so shallow FIFOs land in BSRAM and look like easy savings — but FF-array
  buffers crossing independent clocks **corrupt data on GW5AT** (the debugged "8-char rippling
  band" bug; see the comments in `hdl/ddr3/ddr3_port_cdc.sv` and the DDR3 project notes).
  BSRAM's physically independent clock ports are the fix. Only *single-clock* small FIFOs
  (e.g. `framebuffer_480p`'s rd_fifo) may use `syn_ramstyle="registers"`.
- **`gw_sh` exits 0 on fatal errors.** `tools/build.sh` now greps for `ERROR` lines and rejects
  stale bitstreams; don't bypass it — a raw gw_sh run can leave a previous build's bitstream
  and timing report in `impl/pnr/` looking like a success.

## SDRAM clock phase (ghosting) — historical

- A ghosting artifact on the GW2AR traced to the SDRAM read clock phase (`PSDA_SEL` in the PLL).
  Known-good value is `"1010"` (~225°). This is a clue for any future SDRAM read-data integrity
  issue.

## See also

- [setup-gowin-cli.md](setup-gowin-cli.md) — build & timing-check procedure
- [architecture.md](architecture.md) — the pipeline these traps live in
- `boards/<board>/TODO.md` — current, board-specific open issues

## a2mega: a wedged JTAG chain after a flash-phase operation clears with `reconfig`

After a failed flash write (or any flash-phase op) the GW5A's TAP reads "Chain empty" /
"TDO is stuck at 0" until the configuration logic is reset. On boards whose ESP32 owns
RECONFIG_N (a2p25, a2mega 1.0a5 with firmware rev 105) the CLI command `reconfig` (`+++`,
then `reconfig`, 1 ms low pulse) does that without a USB replug: the chain answered with the
idcode on the next scan (1.0a5 bench, 2026-11-27). Only a power cycle verifies the flash
contents, though — the heartbeat LED after a cold start is still the write verifier.

## a2mega: recovering from a corrupt/interrupted config-flash write (GW5A)

An interrupted `openFPGALoader` flash write leaves a half-written image. The
GW5A then retries booting it, and every subsequent standard flash attempt
fails at "Read ID failed" — because openFPGALoader's **flash phase defaults
to a 10 MHz JTAG clock through the ESP32 bridge, which does not work on this
board**; 500 kHz does (proven repeatedly: dumps, JEDEC ID, bulk erase).

**Decision rule: whenever the board is in an INDETERMINATE state where
flash corruption is possible** — a flash write errored or was interrupted,
the FPGA stops configuring at power-on (no DONE/READY LEDs), or JTAG flash
operations fail unexpectedly — **do not iterate on writes: bulk-erase first**
(`--freq 500000 --bulk-erase`), then flash normally. A blank flash returns
the board to well-understood factory behavior; a half-written image creates
the failure spiral documented above.

Recovery recipe (validated 2026-07-10):
1. `openFPGALoader -c esp32s3 --freq 500000 --bulk-erase`  (JEDEC ID reads
   clean at this speed; the chip is a Winbond W25Q64)
2. Replug the board USB (fresh power window; the chain usually goes dark
   after any flash-phase operation).
3. `tools/flash.sh a2mega` — with the flash blank the board behaves factory-
   fresh and the standard full-speed write + verify completes first try.

While the flash is corrupt the board remains fully usable via SRAM loads
(`tools/flash.sh a2mega --sram`, first-try reliable in a fresh power
window). Related: the ESP32's bit-bang GW5A SPI-flash path (fpgaupdate /
fpgaflash CLI) is NOT yet silicon-validated — its status reads returned
busy/0xFF in both entry modes; do not rely on it until debugged against
openFPGALoader's working 500 kHz sequence.

## ESP32 telnet console (port 23) is key-driven: never paste commands into it

Every byte sent to the a2mega/a2p25 ESP32 telnet console is a hotkey, dispatched at once.
A pasted `spireg 0x75` is **s p i r e g** = select, PD status, I2C scan, HPD retrain,
EQ cycle, **FPGA reload from flash**. On 2026-11-16 a scripted `help` + four `spireg`
lines reloaded the FPGA four times under a running game and left the mux EQ and lane
toggles changed. Line commands exist only after `:` (one per line, empty line exits), and
the serial CLI on USB1 (`+++`) is line-oriented throughout. Key map and safe scripting
recipes: boards/a2mega/docs/ESP32_CONSOLE.md.

## GW5AT: GROUP/GRP_LOC region constraints can make the placer thrash for HOURS

Attempting to close `clk_sym` (135 MHz DP symbol domain) timing on the
a2mega by pinning the DP logic into a placement region
(`GROUP`/`GRP_LOC R[26:46]C[38:70]`) sent Gowin PnR (V1.9.12) into
pathological legalization: ~50 minutes with the CDC FIFO's 13 BSRAMs in
the group, and **9+ hours** (killed) with a logic-only group of ~2k
LUT/FF. A healthy full a2mega build is ~15 min. Do not use region
constraints on this device/toolchain; close timing in RTL instead
(registered decision pipelining — see `hdl/displayport/video/
video_stream_packer.v`). `tools/build.sh` now enforces
`BUILD_TIMEOUT` (default 30 min) so a thrashing PnR fails loudly instead
of eating a workday.

The grammar, for when a region is tried anyway (2026-12-03, the HyperRAM
controller on the 1.0a5 spine): `GROUP grp = {"i_hr_ctrl/*"};` (bare quoted
instance patterns, no `inst` keyword: that reads as an object named `inst`,
CT1135) and `GRP_LOC grp R[60:107]C[60:110];` (no `=`: CT2000 near `=`).
A wrong spelling is cheap to find with a PnR-only run on the existing
netlist (`printf 'open_project X.gprj\nrun pnr\nexit\n' | gw_sh`, a minute
to the constraint reader's first complaint). With the grammar right, the
same run then sat in "Reading constraint file" until the 50-minute CPU cap
killed it, before any placement message: on this device the thrash begins
in the constraint reader's handling of a ~1 k-cell wildcard group, so the
rectangle's correctness never got tested. Region constraints are closed as
a lever here, whatever the coordinates.

## a2mega 1.0a5: BUS_PWR_ACTIVE (V19) takes no pull (2026-11-27)

The slot-power supervisor is a TLV803E (open-drain, active-low) whose output
node is a 22 K / 33 K divider off BUS_5V, so "machine on" is a 3.0 V level
with a 13 kΩ source, and the same node is Q2's gate (the transceiver enable
interlock) and the FPGA input V19. A `PULL_MODE=DOWN` on V19 loaded it below
VIH: the register read 0 with the IIgs on, and Q2 starved, so the whole slot
bus went offline (black screen) with a core that had just run Total Replay
without the port. Constrain V19 `PULL_MODE=NONE`; never put a weak pull on an
FPGA input that shares a resistor-divided node with other logic. Verified the
same evening with `PULL_MODE=NONE`: window reg 0x2F reads 0x8F with the IIgs on
and 0x88 with it off. See `boards/a2mega/docs/BRINGUP_1_0A5_PLAN.md` §6.1.

## The OSD is the video bank, not a second renderer; and MCU writes are not slow (2026-11-30)

The a2fpga OSD architecture: the MCU's text is a second text bank (video bank
1) and `video_control_if.enable` makes the one shared renderer read it with
forced modes, so it gets the renderer's colours and 80 columns. Do not add a
renderer for MCU text. The a2mega's 2026-07-04 ESP32 port did
(`osd_text_overlay`, "needs no arbiter changes"): a second font ROM, a
pixel-clock path that does not close on the 60K, and the renderer's features
lost. Unwound on the PSRAM-spine cores 2026-11-30 (bank 1 read from the OSD
block RAM); see `boards/a2mega/docs/ESP32_ENHANCED_PORT.md`.

Two facts came out of deciding where bank 1 lives, and they apply to any MCU
writer on a shared memory:

- **An MCU write stream arrives at link rate with no back-pressure.** The
  a2mega link is one byte per SCLK (13.5 clk at 4 MHz) and the firmware
  repaints the whole 960-byte page on every scroll; a single-word PSRAM write
  is ~14 clk through `hyperram_ports`. Byte writes straight into a port would
  take the whole memory for 240 µs per scroll. Either keep the MCU's data out
  of the shared memory (the a2mega now reads its OSD page from block RAM as
  video bank 1), or pace the stream: accumulator + FIFO sized for the longest
  starvation of its port, plus a drained flag the firmware polls between
  bursts. The Enhanced's 32-word FIFO has no such flag and no full check; it
  survives because its link delivers a word only every ~86 clk.
- **`hyperram_ports` does not re-pick a port in the cycle its pop lands** (the
  guard that stops a finished request being issued twice). A port with
  back-to-back requests therefore alternates with whatever else is pending,
  whatever the priorities: while framebuffer fetches are pending the shadow
  write port moves one write per ~40 clk (14 + a 25 clk burst), against one
  slot write per 53 clk at 1 MHz. In the bench
  (`boards/a2mega/hdl/esp32/sim/run_osd_text_bank_sim.sh`: behavioural
  controller, synthetic load of 40 fetch bursts per line, a wide write per
  128 clk, DOC and renderer reads) the shadow FIFO peaks at 1 of 16 at 1 MHz,
  3 at 1.125 MHz and overflows at 1.2 MHz (measured in the first version of
  that bench, before the OSD stopped using the arbiter). A simulation
  figure, not a hardware one, but it is the shape of the margin behind reg
  0x74 staying at 0; keep it in mind before adding a client above the
  framebuffer ports.

