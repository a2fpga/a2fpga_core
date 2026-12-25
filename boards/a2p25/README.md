# A2P25 Card

> Status (2026-12-20): describes board revision **displayport2**, the release candidate.
> The boards have arrived and run: the core was first verified on a displayport2 card on
> 2026-12-08, and both gateware variants were run on one on 2026-12-11 (IIgs: picture and sound;
> Apple II: picture, SuperSprite, Uthernet II). The bitstreams now in `impl/pnr/` were rebuilt
> on 2026-12-20 to match later source and **that rebuild has not been run on hardware**: see
> [Bitstreams in this folder](#bitstreams-in-this-folder). The previous revision, displayport1,
> is no longer supported here; its last core is in the git history.

The A2P25 is the A2FPGA Apple II card built around the
[Tang Primer 25K](https://wiki.sipeed.com/hardware/en/tang/tang-primer-25k/primer-25k.html)
SOM (Gowin GW5A-LV25MG121). Board revision **displayport2** has a 64 Mbit HyperBus PSRAM
(Infineon S27KL0642), an ESP32-S3 coprocessor on an 8-bit OSPI link, and a USB-C DisplayPort
Alt Mode output driven from the GW5A's hardened MIPI D-PHY used as a raw serializer (4 lanes,
RBR, 1080p) through an SN75DP130 retimer. Against displayport1 it adds a slot-power sense with
a hardware interlock on the bus drivers' output enable (the drivers cannot turn on with the
Apple off), a dedicated UART between the FPGA and the ESP32, a full-speed USB PHY (TUSB1106)
for the ESP32 on the DisplayPort receptacle, and a WS2812 status LED. It is unreleased.

The card has two USB-C receptacles:

- **USB1** is the ESP32's own port: firmware upload, the serial console, FPGA flashing (the
  ESP32 is the JTAG programmer), and USB host for a stick, hub, remote or Ethernet adapter.
- **The video port** carries DisplayPort to the monitor. It can host USB devices instead of
  USB1 (through a hub or dock) when SETTINGS -> USB HOST PORT is set to VIDEO PORT.

## Two gateware variants

The GW5A-25 is too small for everything at once (98-99% of its logic cells and 54 of 56 block
RAMs are in use), so the card has two full cores built from one source.
`hdl/a2p25_profile.vh` holds the difference. Both run the same ESP32 firmware.

| | `a2p25.gprj` (IIgs) | `a2p25_ii.gprj` (Apple II / II+ / //e) |
|---|---|---|
| Apple II / //e video over DisplayPort 1080p | yes | yes |
| IIgs Super Hi-Res | yes | no |
| IIgs Ensoniq DOC sound | yes | no |
| Mockingboard | yes | yes |
| Disk II and ProDOS hard disk, images served by the ESP32 | yes | yes |
| Uthernet II (ESP32 WiFi, or a USB-Ethernet adapter) | yes | yes |
| SuperSprite (TMS9918 / F18A) | no | yes |
| Videx 80-column card (Apple II+) | no | yes |
| Audio output filter | yes | yes |
| Super Serial Card | no | no |

The framebuffer, the Apple memory shadow and (IIgs variant) the DOC wavetable live in the
HyperRAM. The hard disk card serves volumes up to 32 MB on this board (its SmartPort mode is
switched off here). Slot assignments are set from the on-screen menu. The Videx is not in the
default slot map: on the Apple II variant choose VIDEX 80-COL for slot 3 (the only slot it is
offered in, in place of the Uthernet II) under SLOT ASSIGNMENTS, then `PR#3` on an Apple II+.

## Bitstreams in this folder

`impl/pnr/a2p25.fs` and `impl/pnr/a2p25_ii.fs` are the builds of record for the two variants.
The current pair was built on 2026-12-20 with Gowin V1.9.12.04-1, three place-and-route runs
each with no timing violations. They have **not** been run on hardware. Against the pair that
was run on 2026-12-11 they add later changes to the hard disk card and to the memory shadow
writes; the second was written for the a2mega and has not run on an a2p25. Use them with
ESP32 firmware built from the same commit.


## Building

```bash
tools/build.sh a2p25                     # a2p25.gprj, the IIgs variant (the default project)
GPRJ=a2p25_ii.gprj tools/build.sh a2p25  # the Apple II / II+ / //e variant
```

There are two bench projects beside the cores: `a2p25_dp_test.gprj` (DisplayPort colour bars)
and `a2p25_psram_test.gprj` (the HyperRAM eye-scan test at CK 108 MHz with device detection,
for the Xccela second source). Pass `GPRJ=<file>` to build them. Build with `bit_security 0`
as every GW5A project here does (see `docs/gotchas.md`). Neither core has room to spare:
adding a feature to one means taking another out.

## Bringing up a board from blank

The FPGA is flashed **through the ESP32**, so the firmware goes on first. The sequence below
was proven end to end on a blank displayport1 card (2026-11-15, firmware revision 225). The
displayport2 cards run this firmware and these bitstreams, but a from-blank run of exactly
these steps with revision 226 is not on record here: report what differs.

Do all of it with **the Apple II switched off** and the card on the computer by USB1.

**1. Build and upload the ESP32 firmware.** Needs `arduino-cli` with the esp32 core (3.3.5
is the version used here; `make init` installs the core).

```bash
cd boards/a2mega/src/a2fpga_esp32
make clean
make BOARD_REV=226 DP_TEST=0 compile
make BOARD_REV=226 DP_TEST=0 PORT=/dev/cu.usbmodemXXXX upload
```

- `BOARD_REV=226` is displayport2. **225 is displayport1 and has a different pin map: do not
  put a 225 image on a displayport2 card.**
- `DP_TEST=0` builds for the full cores. The Makefile's default, `DP_TEST=1`, is for the
  `a2p25_dp_test` bench bitstream only and must not be paired with a full core.
- A blank ESP32-S3 shows up as "USB JTAG/serial debug unit" and esptool resets it into
  download mode by itself. If the upload cannot connect, hold S2 (BOOT) and tap S1 (EN).
- Do not open the serial port while the upload runs.

**2. Check the FPGA answers through the ESP32.**

```bash
tools/bin/openFPGALoader-a2mega2 -c esp32s3 --detect
```

Expect a Gowin GW5A-25 (IDCODE `0x0001281B`). `tools/bin/openFPGALoader-a2mega2` is the
patched loader `tools/flash.sh` uses for this board.

**3. Flash the gateware.** `tools/flash.sh` refuses to choose between this board's four
projects, so name one:

```bash
GPRJ=a2p25.gprj    tools/flash.sh a2p25   # IIgs
GPRJ=a2p25_ii.gprj tools/flash.sh a2p25   # Apple II / II+ / //e
```

It writes the config flash and reads it back to verify (about 5 minutes). To flash a specific
file instead of the one in `impl/pnr/`, add `FS=<path to .fs>`.

**4. Set up WiFi and storage.**

- WiFi: open the serial console on USB1, type `+++` to enter the command line, then
  `wifi <ssid> <password>`. Opening the port on macOS resets the ESP32. Once joined, the
  card has a telnet console on port 23 and FTP on port 21.
- **The telnet console acts on single keystrokes**, and some of them act on the card at once
  (`g` reloads the FPGA, `r` retrains the display link, `v` simulates a replug). Type `:` to
  get a command line and `q` to quit. In scripts, end each command with a bare carriage
  return, not CR LF: the extra line feed leaves the command line and the rest is taken as
  keystrokes.
- Storage: a USB stick on USB1, directly or through a hub. Format it **FAT32 on a Master
  Boot Record** (not GUID, not exFAT), or the firmware logs `USB STICK: MOUNT FAILED`. On a
  Mac: `diskutil eraseDisk FAT32 DISK_IMG MBRFormat /dev/diskN`, then
  `touch /Volumes/DISK_IMG/.metadata_never_index` so Spotlight leaves the stick alone.
- Disk images go in the stick's root under fixed names, or are picked from the on-screen
  menu: `disk1` and `disk2` (`.dsk`, `.do`, `.po`, `.2mg`, `.nib`) for the Disk II drives,
  `hdd1` to `hdd4` (`.hdv`, `.po`, `.2mg`) for the hard disk card.

**5. Power up in the Apple.** Disconnect the computer from USB1 first if USB1 is to host the
stick: with a computer attached in the first 5 seconds after reset, the card stays a USB
device and hosts nothing. The status LED tells you where it is:

| LED | Meaning |
|---|---|
| blue | ESP32 running, the FPGA has not answered yet |
| yellow | FPGA up, looking for storage (the Apple II is held in reset) |
| green | running, Apple II released (dim when the slot is unpowered) |
| cyan | bench firmware mode (`DP_TEST=1`) |
| magenta | FPGA flash or firmware install in progress |
| white | update file verified and waiting for confirm, or install done |
| red | update check or install failed |
| blinking red | the FPGA answered once and has been silent for over 10 seconds |

The Apple II is held in reset whenever the ESP32 is not running (blank, crashed, in download
mode), so a card with no firmware keeps the machine from starting.

## Updating a working board

- **Firmware:** copy `build/a2fpga_esp32.ino.bin` to the stick (or
  `curl -T build/a2fpga_esp32.ino.bin ftp://<board-ip>/`), then on-screen FIRMWARE ->
  UPDATE MCU, or `fwupdate <file>` and `fwupdate go` on the console. `make ... upload` over
  USB1 also works.
- **Gateware:** step 3 above, with the Apple II off.

## ESP32-S3 coprocessor

The board runs the **shared a2mega ESP32-S3 firmware** (`boards/a2mega/src/a2fpga_esp32/`)
built as board revision 226: USB-C PD and DP Alt Mode entry (FUSB302B, mux control, HPD
reconstruction from PD VDMs), the Enhanced feature set over the OSPI link (on-screen menu and
console, Disk II and hard disk image serving, slot configuration, reset hold), WiFi with a
telnet console and FTP, USB host (stick, hub, HID remote, USB-Ethernet), Bluetooth HID, and
the JTAG bridge used for flashing.

Storage is USB mass storage on the ESP32's host port, with a small LittleFS volume as the
fallback; there is no SD card. The displayport2 pin map is in
`boards/a2mega/src/a2fpga_esp32/board_pins.h` (revision 226).


## Documentation

- [Project documentation wiki](../../docs/README.md) — Gowin CLI setup, architecture, conventions, gotchas
- [Agent & contributor guide](../../AGENTS.md)
- [src/README.md](src/README.md) — points at the shared ESP32 firmware in `boards/a2mega/src/` (the previous revision's firmware was deleted 2026-10-25)
