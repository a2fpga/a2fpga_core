# What's New — A2N20v2-Enhanced EXPERIMENTAL @RELEASE_DATE@

**Previous release:** `12-14-2024` (A2N20V2-FIRMWARE-12-14-2024)

> ## ⚠️ Experimental
>
> This is an **experimental** release published so you can try new capabilities
> early and tell us what breaks. It is not a production release and has not been
> through the testing the 12-14-2024 firmware had.
>
> Everything is reversible — see "Reverting to stock" in `INSTRUCTIONS.md`.

---

## Read this first

**This is not an incremental update to the 12-14-2024 firmware.** The
"Enhanced" firmware line is entirely new — it did not exist at the last release.

**Your hardware doesn't change.** This runs on the same A2N20v2 card with a Tang
Nano 20K you already have. "Enhanced" describes the firmware, not a different
product. Nothing needs to be bought, modified, or soldered.

**What changed is that the card is no longer alone.** The Tang Nano 20K's BL616
microcontroller — previously idle, used only as a USB programming bridge — now
runs as a full coprocessor alongside the FPGA. That single change is what makes
everything below possible.

---

## The headline: the card no longer needs a PC

Once flashed, the card runs standalone. Plug a USB hub into the Debug port with
a game controller and a USB stick, and the card serves its own disks, shows its
own menu, and updates its own firmware. No computer, no cables, no card removal.

---

## New capabilities

### Disk images from USB or SD — read *and* write

The card now serves Apple II disk images directly from a FAT32 USB stick or SD
card. Images are read on demand, so they aren't limited by FPGA memory.

| Slot | Card | Formats |
|---|---|---|
| 5 | Disk II controller (two drives) | `.dsk`, `.do`, `.po`, `.2mg`, `.nib` |
| 6 | ProDOS hard disk (two units, bootable) | `.hdv` up to 32 MB, `.po`, `.2mg` |

Sector order is auto-detected — DOS 3.3 and ProDOS-order images both just work.

### On-screen menu, driven by a game controller

Press **SELECT** on an XInput controller (8BitDo SN30 Pro or similar) for a
full-screen menu overlaid on your Apple II display: browse and mount disk
images, navigate subdirectories, change slot assignments, and run firmware
updates. No Apple II keyboard interaction required.

USB keyboards and HID media remotes also work as menu input.

### Networking — emulated Uthernet II

An emulated **Uthernet II (WIZnet W5100)** in slot 3, bridged through a USB
Ethernet adapter plugged into the card. The card pulls its own DHCP address.
Works with IP65, ADTPro, and Contiki.

Supported adapters: Realtek RTL8152 and ASIX AX88772x.

### Super Serial Card modem bridge

The Super Serial Card in slot 2 can now bridge **Hayes AT commands over TCP** —
point vintage terminal software at a modern host and dial out. Classic BBS
software works against real internet endpoints.

### Videx 80-column card for the Apple ][+

An emulated **Videx VideoTerm** 80-column card, for Apple ][+ owners. `PR#3`
switches to 80 columns, and **Microsoft SoftCard CP/M boots in 80 columns**.

- Apple ][+ only, slot 3 only: choose **VIDEX 80-COL** for slot 3 in the
  menu's **SLOT ASSIGNMENTS** (it replaces the Uthernet II there)
- Framebuffer (`_fb`) core only
- Survives RESET and FPGA updates like a real card: the 80-column screen keeps
  working without a power-cycle

Thanks to Brent Rector, whose Videx emulation this is built on.

### Update firmware without a PC — including the FPGA core

Both halves of the card update themselves from the USB stick through the menu:

- **MCU firmware** — copy the `.bin` to the stick, pick it in the menu
- **FPGA core** — the MCU reprograms the FPGA over bit-banged JTAG

Updates are staged and fully verified before anything is overwritten, so a
corrupt or interrupted copy can't damage what's installed. For most users this
is the last time `openFPGALoader` is needed — and on unfused boards it is the
*only* update path, since those lose JTAG on install.

Use the `.bin` for the on-screen updater; the `.fs` is for `openFPGALoader`.
Both are shipped for each core.

### Remote access for troubleshooting

- **Telnet console** — reach the card's menu and diagnostics over the network
- **FTP server** — move disk images on and off the storage volume without
  pulling the USB stick

### Status LED

The Tang Nano 20K's RGB LED is now an FPGA-driven liveness indicator that
reports honest status even when the MCU is wedged. Green means healthy. The full
decoder is in `INSTRUCTIONS.md` — it's the fastest first diagnostic and the most
useful thing to include in a bug report.

---

## Video

### New: beam-accurate framebuffer core

The `_fb` core renders video at true Apple II timing into a memory framebuffer,
read out to HDMI separately. **Beam-racing software displays correctly**, and
memory timing jitter lands in the buffer instead of on your screen.

This is the architecture from the A2N20v2-GS board, brought to the full Enhanced
peripheral set. **It's the main reason this release exists** — it's the piece
most in need of testing against real software.

Two cores are included. They share the standard peripherals and differ in
video and memory timing; the Videx 80-column card is in the `_fb` core only.
Start with `_fb`; the baseline core is there as a known-quantity fallback. See
`INSTRUCTIONS.md` for the comparison.

### Also fixed

- Faint flicker in 80-column text
- Cold-boot video wedge (VGC fetch handshake)
- Screen corruption from dropped bytes on the MCU→FPGA display path

---

## Audio

**Ensoniq DOC 5503** — IIgs audio with 32 oscillators. Plus the existing
Mockingboard (slot 4), SuperSprite/F18A (slot 7), and Apple II speaker, all over
HDMI.

---

## Under the hood

Not user-visible, but it's what the above is built on:

- New memory abstraction with SDRAM and DDR3 multi-port backends
- Shared bus and memory implementation across the a2n20v2, GS, and Enhanced
  boards — fixes land everywhere at once
- Dual-rate SDRAM: 108 MHz memory clock on a split clock domain
- SHR aux memory moved into SDRAM, freeing 16 BSRAM blocks
- MCU firmware migrated to bouffalo_sdk v2.3.27 / CherryUSB v1.5.3
- The vestigial PicoSoC soft core and its RISC-V firmware are gone — the BL616
  replaces it

---

## Flashing improvements

- **Flash safety guardrails** — the flashing tool refuses writes that could
  disable your board's USB programming interface
- **eFuse-aware bootloader handling** — the tool reads your board's security
  state and picks the correct bootloader automatically. Fused and unfused Tang
  Nano 20Ks both work, with the same command.
- **Read-back verification** (`--verify-flash`) — proves the write landed
- **Two flashes, not three.** Earlier internal procedures had an extra step to
  restore JTAG. On a **fused** board it turned out to be unnecessary: connect
  your computer *first*, then power the board, and the programmer stays
  available. (On an unfused board JTAG goes away for good — see Known
  limitations.) See `INSTRUCTIONS.md`.

---

## Known limitations

- **Unfused boards lose USB-JTAG permanently once flashed.** On unfused silicon
  the firmware has to live at flash address `0x0` — the same place the USB-JTAG
  bridge would go — because no bootloader that runs on unfused chips can
  chain-load from anywhere else. After installing, `openFPGALoader` will never
  see the board again, and the card presents no USB device to your computer at
  all. **This is expected, not damage.** Update the FPGA from the on-screen
  **FPGA UPDATE** menu using `fpga/*.bin`, and the MCU via the UPDATE button,
  which always works. Fused boards keep JTAG.
- **An MCU firmware update doesn't reset the Apple II.** The board restarts
  itself and the menu, USB devices, network and disks come back on their own
  (no power-cycle), but the Apple II keeps running whatever it was running.
  Press RESET afterward if you want a fresh boot. An **FPGA** update resets
  the Apple II, the same as pressing RESET: software that survives RESET
  (CP/M, for example) warm-starts without its sign-on banner. Power-cycle for a
  completely fresh boot.
- **Some 8BitDo Bluetooth models connect then drop.** Open issue. Wired XInput
  controllers are reliable.
- **USB hub plug order matters.** Devices already attached when the board powers
  up are detected reliably; hot-plugging into a hub with other live devices is
  sometimes missed. Power-cycle with everything plugged in.
- **Windows flashing instructions are unverified.** They follow upstream
  documentation but haven't been confirmed end-to-end on this board. Reports
  from Windows users are especially welcome.
- **Boards older than v3921 are not supported** (they need a capacitor
  desoldered for the FPGA↔MCU link). Every publicly sold Tang Nano 20K is v3921.

---

## Reporting

Please report what you find — that's the point of this release. `INSTRUCTIONS.md`
lists the six things to include. The most valuable are the **status LED
behavior** and the **`eFuse state:` line** the flashing tool prints.

[github.com/a2fpga/a2fpga_core/issues](https://github.com/a2fpga/a2fpga_core/issues)
