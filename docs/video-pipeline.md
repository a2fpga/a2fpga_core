# Video Pipeline & Display Paths

> Status (2026-10-25): the DisplayPort backend (a2mega, a2p25) and the Enhanced framebuffer
> build added; board lists re-read from the tops. The DebugOverlay switches moved to the
> build profiles.

How Apple II video gets from the bus to the monitor: HDMI 720x480 on the Tang Nano boards,
DisplayPort 1080p on the a2mega and a2p25. The core's design **decouples the video generator
from the display backend** through one interface,
[`pixel_stream_if`](../hdl/video/pixel_stream_if.sv). This page covers that model, the two
consumer modes, the architectural direction, the interface contract, and **how to add a new
video generator** (e.g. a Videx 80-column card).

## The model: generators → `pixel_stream_if` → a consumer

A **video generator** turns Apple video memory into a stream of pixels and pushes them into
`pixel_stream_if`. It **knows nothing about what happens next** — whether a framebuffer exists,
what memory the board has, or how the frame reaches HDMI. A **consumer** on the far side of the
interface owns all of that. There are two consumers, and each board picks one:

| Consumer | Path name | Mechanism | Off-chip RAM? | Beam-racing |
|---|---|---|---|---|
| [`framebuffer_writer`](../hdl/video/framebuffer_writer.sv) | **Apple-timed framebuffer** | Generator clocked by Apple video timing; pixels captured into SDRAM / DDR3 / HyperRAM, the display scans out the finished frame | Required | **Kept intact** |
| [`direct_display`](../hdl/video/direct_display.sv) | **Display-locked render** | Generator clocked by the HDMI pixel clock; pixels go straight to the HDMI encoder | None | Breaks |

The two consumers differ in **which clock the generator is timed against**, and that single fact
determines whether Apple software that uses *beam-racing* keeps working.

> **Beam-racing is an Apple-side application technique — not something the A2FPGA does.** An
> Apple program races the video beam by rewriting display memory (or flipping soft switches) in
> step with the scan, producing effects that change partway down a single frame (e.g. mid-frame
> mode splits in games like *Arkanoid* and *Bugz*). The A2FPGA's job is to reproduce the Apple's
> display faithfully; the question for each consumer is whether it **keeps these techniques
> intact** or **breaks** them.

### Apple-timed framebuffer (consumer: `framebuffer_writer`)

Timing (`hsync`/`vsync`/`scanline`) is synthesized from the Apple bus by
[`scan_timer`](../hdl/video/scan_timer.sv), so the generator captures each Apple scanline *as the
Apple produces it* and the writer stores it in an off-chip framebuffer. A display reader scans
the finished frame out at HDMI timing.

- **Clocks:** generator + writer run on `clk_logic` (~54 MHz), gated by a `pixel_clk_en` strobe
  at the Apple capture rate; the framebuffer is read out on the HDMI pixel clock — the buffer is
  the clock-domain boundary.
- **Board framebuffer:** [`sdram_framebuffer`](../hdl/video/sdram_framebuffer.sv) on the GS and
  the Enhanced `_fb` build (720x480 HDMI); [`framebuffer_1080p`](../hdl/video/framebuffer_1080p.sv)
  on the a2mega and a2p25 (source-resolution lines scaled x3/x5 into a centred 1920x1080 raster
  for the DisplayPort core). [`framebuffer_480p`](../hdl/video/framebuffer_480p.sv) is the 480p
  ancestor of the 1080p module.
- **Format changes (`framebuffer_1080p`):** `fb_width` / `fb_height` change at the Apple's vsync,
  which is asynchronous to the output raster. The read side takes them once per output frame, on
  raster line 0, and shows the border colour for the frame(s) in which the single buffer still
  holds lines of the previous format (one frame per switch into or out of SHR or Videx). Taken
  live, the line pitch, width and height changed in the middle of an output frame and exposed
  the tail of the previous SHR picture, which the shorter Apple frames never overwrite. Bench:
  `sim/framebuffer_1080p/run.sh`.
- **Boards today:** `a2mega` (DDR3), `a2p25` (HyperRAM), the `a2n20v2-Enhanced` `_fb` build
  (SDRAM); the deprecated `a2n20v2-GS` build was the first SDRAM user.
- **Beam-racing: kept intact** — because capture is clocked by the Apple's own video timing,
  software that races the beam (*Arkanoid*, *Bugz*) reproduces faithfully; the finished frame is
  just presented to HDMI delayed by up to one frame, which is invisible. Video memory is
  fetched live per scanline, and `apple_video_gen` takes the soft switches at the start of
  **every scanline** (`MODE_LATCH_PER_LINE = 1`, the default), so a mid-frame mode split lands
  on the right line. Granularity is one scanline: a switch flipped mid-line applies from the
  next line, not mid-line as on the real machine.

> **Why the framebuffer is the consumer that keeps beam-racing intact** (it's counterintuitive):
> the win isn't the buffer itself, it's that the generator is clocked by the *Apple's* video
> timing rather than HDMI's, so it samples each line in the same timing relationship the
> application assumed. The buffer just bridges the two unsynchronized clock domains.

### HDMI-locked render (consumer: `direct_display`)

[`direct_display`](../hdl/video/direct_display.sv) drives `pixel_clk_en` from the **HDMI** pixel
clock and sends RGB straight to the HDMI encoder — same generators, no framebuffer.

- **Clock:** the generator runs gated by the HDMI pixel clock.
- **Off-chip RAM:** none. This is the path for boards that have no framebuffer memory, or that
  don't intend to spend it on video: the classic `a2n20v2`, and the classic and `_dualrate`
  Enhanced builds (their SDRAM holds shadow memory, the DOC wavetable and the disk windows, not
  a frame).
- **Beam-racing: breaks** — with no buffer to bridge the Apple-vs-HDMI clock mismatch, VRAM is
  sampled whenever the HDMI scan arrives, so mid-frame effects land at the wrong place and tear.
  This is an inherent limit of having no framebuffer, **not** a defect of `direct_display`.
  Instantiate `apple_video_gen` with `MODE_LATCH_PER_LINE(0)` here: the soft switches are then
  taken once per frame, so a mode change never tears partway down the HDMI frame.
- On `a2n20v2-GS`, `USE_DIRECT_DISPLAY` (default `0` = framebuffer) selects this consumer. It was
  first added to isolate SDRAM "ghosting" artifacts, and is now the intended model for
  framebuffer-less boards (see the direction below).

## Architectural direction: one renderer model for every board

**Every board should converge on this model — pixel-stream generators plus a consumer — so the
generators are written once and the framebuffer is invisible to them.** Concretely:

- **New generators target `pixel_stream_if`** (the `apple_video_gen` / `vgc_gen` style), never
  the HDMI raster directly.
- **The legacy raster-driven generators** — [`apple_video`](../hdl/video/apple_video.sv) and
  [`vgc`](../hdl/video/vgc.sv) — survive as the non-pixel-stream fallback in the `a2n20v2` and
  Enhanced tops (`USE_PIXEL_STREAM`) and in the deprecated `a2n9`/`a2n20v1`; the a2mega, a2p25
  and GS tops are pixel-stream only. The direction is still to retire the fallback so every
  board runs the *identical* generators, with only the consumer differing.
- **`direct_display` is a first-class output model, not a test fixture.** It began as a
  ghost-isolation aid; it becomes the standard HDMI-locked consumer for any board that can't or
  won't carry a framebuffer.
- **The framebuffer is hidden from the renderer.** A board with off-chip memory uses
  `framebuffer_writer` (and gets beam-racing for free); a board without it uses `direct_display`.
  The generator code is identical — the choice is a single consumer swap in `top.sv`.

The payoff: one set of video generators to maintain and test, new display features land on every
board at once, and the only per-board video decision is **"framebuffer or direct."**

## Display backends: HDMI and DisplayPort

The consumer's output goes to one of two encoders:

- **HDMI 720x480** ([`hdl/hdmi/`](../hdl/hdmi/hdmi.sv), the hdl-util core): all Tang Nano boards.
  The pixel clock is 27 MHz; `direct_display` or the SDRAM framebuffer's line buffer feeds RGB
  and the audio sample words into `hdmi`.
- **DisplayPort 1080p** ([`hdl/displayport/`](../hdl/displayport/README.md), `dp_transmitter`):
  the a2mega (USB-C Alt Mode, 2-lane HBR through the GW5A SERDES, `transceiver_bank_gowin.v`) and
  the a2p25 (4-lane RBR through the GW5A-25's hardened MIPI D-PHY used as a raw serializer,
  `boards/a2p25/hdl/dp/`, then an SN75DP130 retimer). The DP core is **pull-style**: it owns
  `clk_pixel` (148.5 MHz from its own PLL) and emits `cx`/`cy`; `framebuffer_1080p` answers with
  the RGB for those coordinates from its line buffer. Link training, DPCD, EDID and the link
  policy (a census of hubs and converters decided it) are handled in fabric by
  `auxch/channel_managemnt.v`; audio travels as secondary-data packets (`audio/sdp_engine.v`).
  The a2mega's AUX front end, link policy and the adapter census are documented under
  `boards/a2mega/docs/`; the a2p25's analog chain in
  DP_ALTMODE_DPHY_DESIGN.md.

Both backends sit behind the same generator/consumer seam; the choice is a board fact.

## The `pixel_stream_if` contract

[`pixel_stream_if`](../hdl/video/pixel_stream_if.sv) is the seam between a video **generator**
and a **consumer** (`framebuffer_writer`, `direct_display`, or a testbench). All signals are
synchronous to the consumer's clock (typically `clk_logic`).

| Signal | Dir (generator modport) | Meaning |
|---|---|---|
| `pixel_clk_en` | input | Clock enable. Advance exactly one pixel on each cycle it's high. **Not a clock.** |
| `hsync` | input | Scanline-start pulse (1 cycle). |
| `vsync` | input | Frame-start pulse (1 cycle). With `scan_timer` it is the **same cycle** as scanline 0's `hsync` — see the mode-latch rule below. |
| `scanline` | input `[8:0]` | Current scanline number (0–261). |
| `r`,`g`,`b` | output `[7:0]` | RGB888 for the current pixel. |
| `active` | output | High during valid visible pixels. |

**Generator obligations** (learned the hard way — see [gotchas.md](gotchas.md)):

- Advance the pixel pipeline **only** on `pixel_clk_en`; present the pixel on the same enabled cycle.
- **`active` timing matters and differs per generator.** `vgc_gen`'s `active` must be
  **combinational** (a registered `active` causes a phase mismatch with the consumer's pixel
  sampling); `apple_video_gen`'s `active` may be **registered** because its fetch runs
  concurrently. Get this wrong and you get column/phase artifacts. See [gotchas.md](gotchas.md).
- Allow a few pixels of **warm-up** before asserting `active` if your output depends on
  artifact history (NTSC-style coloring).
- Don't assume back-to-back pixels: the framebuffer consumer strobes `pixel_clk_en` with a gap
  (**`GAP_CYCLES ≥ 2`** — the DDR3 write group needs a 1-cycle gap), and `direct_display`
  strobes it at the HDMI pixel rate. Your generator must be correct for any `pixel_clk_en` cadence.
- **Never set a line up from a mode the line is not rendered with.** With the Apple-timed
  consumer `vsync` and scanline 0's `hsync` coincide, so a generator that latches its mode at
  `vsync` and computes the line address at `hsync` uses the *old* mode for the address and the
  *new* one for rendering on the first frame after a switch (Total Replay's attract mode showed
  this as a one-frame flash on line 0). `apple_video_gen` keeps a free-running registered copy
  of the switches and loads its per-line registers from it at the line-start `hsync`; test:
  [`sim/apple_video_gen/`](../sim/apple_video_gen/run.sh). `vgc_gen` keeps SHR on/off per
  frame (the board's output mux and the framebuffer geometry switch per frame), but its line-0
  start reads the switch itself on the `vsync` cycle, as the mux does; test:
  [`sim/vgc_gen/`](../sim/vgc_gen/run.sh).
- **VRAM reads are not part of this interface.** The generator owns its own memory-read ports
  (`video_address_o`/`video_rd_o`/`video_data_i`, or `vgc_*`), kept separate so memory
  arbitration is decoupled from pixel timing.

## Adding a new video generator (e.g. Videx 80-column)

Use [`apple_video_gen`](../hdl/video/apple_video_gen.sv) and
[`vgc_gen`](../hdl/video/vgc_gen.sv) as templates, and **target `pixel_stream_if`** — never write
a new HDMI-raster-driven generator. A pixel-stream generator works with *both* consumers
unchanged: feed it to `framebuffer_writer` on a framebuffer board, or to `direct_display` on one
without, and it runs on every board.

A generator module should:

1. **Expose the `pixel_stream_if.generator` modport** and honor the contract above (work for any
   `pixel_clk_en` cadence).
2. **Consume the bus/mode interfaces it needs:**
   - [`a2bus_if`](../hdl/bus/a2bus_if.sv) to snoop the Apple bus (decode your card's soft
     switches / I/O, e.g. Videx mode and bank registers).
   - [`a2mem_if`](../hdl/memory/a2mem_if.sv) and/or `video_control_if` for shared mode state
     (TEXT/HIRES/COL80/etc.) and external enable.
3. **Drive its own memory-read port** for whatever it displays (character ROM / screen RAM),
   the way the existing generators route `video_*` / `vgc_*`.
4. **Produce RGB888 + `active`** on `pixel_clk_en` cycles, latching mode/base-address at the
   line-start `hsync` (per frame instead for an HDMI-locked consumer) — see the mode-latch rule above.

To wire it into a board, instantiate it alongside the existing generators and feed its
`pixel_stream_if` into the board's consumer (`framebuffer_writer` or `direct_display`), or
multiplex it with the existing generators the way `a2mega`/`GS` select between `apple_video_gen`
and `vgc_gen`.

## Module reference

| File | Role |
|---|---|
| [`pixel_stream_if.sv`](../hdl/video/pixel_stream_if.sv) | Generator↔consumer interface |
| [`apple_video_gen.sv`](../hdl/video/apple_video_gen.sv) / [`vgc_gen.sv`](../hdl/video/vgc_gen.sv) | Pixel-stream generators (the model to use) |
| [`apple_video.sv`](../hdl/video/apple_video.sv) / [`vgc.sv`](../hdl/video/vgc.sv) | **Legacy** HDMI-raster generators — to be migrated onto the pixel-stream generators |
| [`scan_timer.sv`](../hdl/video/scan_timer.sv) | Synthesizes Apple-timed `hsync`/`vsync`/`scanline` from the bus |
| [`framebuffer_writer.sv`](../hdl/video/framebuffer_writer.sv) | Consumer: pixel stream → framebuffer write port |
| [`sdram_framebuffer.sv`](../hdl/video/sdram_framebuffer.sv) | SDRAM frame store, 720x480 HDMI scanout (GS, Enhanced `_fb`) |
| [`framebuffer_1080p.sv`](../hdl/video/framebuffer_1080p.sv) | DDR3 / HyperRAM frame store, 1080p DisplayPort scanout (a2mega, a2p25) |
| [`framebuffer_480p.sv`](../hdl/video/framebuffer_480p.sv) | 480p variant the 1080p module was derived from |
| [`dp_transmitter.sv`](../hdl/displayport/dp_transmitter.sv) | DisplayPort transmitter core (pull-style video front end) |
| [`direct_display.sv`](../hdl/video/direct_display.sv) | Consumer: pixel stream → HDMI (HDMI-locked, no buffer) |
| [`f18a_gen.sv`](../hdl/video/f18a_gen.sv) | F18A/TMS9918A (SuperSprite) generator |
| [`debugoverlay.sv`](../hdl/debug/debugoverlay.sv) | On-screen status overlay (see below) |

## Debug overlay (on-screen status / diagnostics)

[`hdl/debug/debugoverlay.sv`](../hdl/debug/debugoverlay.sv) is the project's
**on-screen status channel**. It sits at the very end of the pipeline, taking the
final RGB (`r_i/g_i/b_i`) and compositing a small overlay on top before the HDMI
encoder — so it draws **over whatever is on screen** (Apple II, SHR, anything)
without disturbing video memory or the `video_control_if` mode. Shared by every
board (`a2mega`, `a2n20v2`, `a2n20v2-GS`, `a2n20v2-Enhanced`, `a2p25`).

It renders, top-left:
- a 14-char **VERSION** string (each board passes its `BUILD_DATETIME`),
- **`NUM_HEX_BYTES`** (default 8) hex bytes from the `hex_values[]` input, and
- two 8-bit rows from `debug_bits_0_i` / `debug_bits_1_i`.

**Enable:** the board profile switches it (`A2_INSTR_DEBUG_OVERLAY`; on the Enhanced
`A2_INSTR_FORCE_DEBUG_OVERLAY` makes it always-on, default 0) or the runtime toggle (the
**`s2`** button on the Tang Nano boards; the ESP32 menu on the a2mega). It is off in the
a2p25 profile since the first clean full-core fit, and off in the a2mega profile since
2026-12-24 (the ESP32 debug registers carry what it showed). On the a2mega it is a stage of the
clk_pix chain (the framebuffer's `H_TRIGGER_LEAD` is counted through it), so off there is a
stage-preserving bypass (`ENABLE=0` keeps the pipeline registers), not a removal (see [build_profiles.md](build_profiles.md)). When you
need to surface a value on screen, this is the mechanism — don't fight the text-screen /
`video_control` override.

**Driving it from the BL616/MCU (a2n20v2-Enhanced):** wire what you want to show
into the `DebugOverlay` instance's `hex_values`/`debug_bits` in
[`boards/a2n20v2-Enhanced/hdl/top.sv`](../boards/a2n20v2-Enhanced/hdl/top.sv).
`bl616_spi_connector` already has **5 MCU read/write scratch registers**
(`scratch_r[0..4]`, SPI regs `0x07`, `0x0C`–`0x0F`); expose them as module
outputs and connect them to `hex_values`, then have the firmware
`fpga_spi_reg_write(0x07/0x0C..0x0F, status)` at each stage. With
the force switch on the values appear immediately — a reliable status/heartbeat
channel that works in **any** USB role (the SPI link is independent of USB),
which is exactly what you want when the firmware presents no serial console
(e.g. USB-host builds). The default `hex_values` wiring currently shows DOC/Ensoniq
oscillator state + Apple II mode flags — repurpose or extend it for your probe.

## See also

- [gotchas.md](gotchas.md) — the generator-timing traps (combinational vs registered `active`,
  `GAP_CYCLES`, generate-block wire declarations).
- [memory_bandwidth_analysis.md](memory_bandwidth_analysis.md) — framebuffer bandwidth budget.
- [memory-system.md](memory-system.md) — the framebuffer memory backends and port arbitration.
- [architecture.md](architecture.md) — where the video pipeline sits in the whole design.
