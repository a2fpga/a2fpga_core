> ## ⚠️ EXPERIMENTAL pre-release
>
> Published so you can try the new capabilities early and tell us what breaks.
> It has not been through the testing the 12-14-2024 firmware had. Everything
> is reversible: see "Reverting to stock" in `INSTRUCTIONS.md`.

**A2N20v2-Enhanced firmware, @RELEASE_DATE@.** For the A2N20v2 card with a Tang Nano
20K. Same hardware you already have: nothing to buy, solder or remove.

The Tang Nano 20K's BL616 microcontroller, previously just a USB programming
bridge, now runs as a full coprocessor alongside the FPGA. Once flashed, the card
runs standalone: plug a USB hub into the Debug port with a game controller and a
USB stick, and it serves its own disks, shows its own menu and updates its own
firmware.

## Download

Download **`a2n20v2-enhanced-EXPERIMENTAL-@RELEASE_DATE@.zip`** below and unzip it.
Everything you need is inside, including the step-by-step guides.

| Inside the zip | What it's for |
|---|---|
| `UPGRADING.md` | **Start here if you're on a 2024 firmware.** One-page upgrade guide |
| `INSTRUCTIONS.md` | The full procedure: first install, updates, troubleshooting, reverting |
| `CHANGES.md` | Everything new since 12-14-2024, plus known limitations |
| `fpga/` | FPGA cores: `.fs` for `openFPGALoader`, `.bin` for the on-screen updater |
| `mcu/` | MCU firmware (`MCU-host` = the normal build) and the `a2n20-mcu-program` flashing tool |
| `recovery/` | Factory bootloaders for fused and unfused boards |
| `CLAUDE.md`, `.claude/` | Guidance for an AI coding agent helping you flash (optional) |
| `SHA256SUMS` | Checksums for every file |

## Upgrading from the 2024 firmware, in short

You need a computer once. The full version is `UPGRADING.md`.

1. **FPGA first**, from your computer over USB:
   `openFPGALoader -b tangnano20k -f --verify fpga/a2n20v2_enh-FPGA-fb-@RELEASE_DATE@.fs`
   (takes 3–4 minutes and looks stalled; don't interrupt it)
2. **Then the MCU**, with the board in boot mode (hold UPDATE while plugging in USB):
   `python3 ./a2n20-mcu-program --install --firmware a2n20v2_enh-MCU-host-@RELEASE_DATE@.bin --port <PORT> --non-interactive --verify-flash`
   from the `mcu/` folder. Needs Python 3.12 or older with `bflb-iot-tool`.
3. Put the card in the Apple II. The status LED should turn **green**; press
   **SELECT** on the controller for the menu.

**Fused or unfused board? You don't need to know.** `--install` reads the
board's eFuse state and installs to the right address (fused `0x40000`,
unfused `0x0`). On an **unfused** board the computer can no longer see the
board afterwards. That is expected, not damage: from then on the FPGA is
updated from the on-screen **FPGA UPDATE** menu using `fpga/*.bin`.

If your board shows up only as a serial port called "Bouffalo CDC DEMO",
see Step 1 of `UPGRADING.md` first.

**After this upgrade, no computer is needed:** copy a newer release's `.bin`
files to the USB stick and use **FIRMWARE UPDATE** / **FPGA UPDATE** in the menu.

## Highlights

- **Disk images from USB or SD, read and write.** Disk II in slot 5 (`.dsk`,
  `.do`, `.po`, `.2mg`, `.nib`) and a bootable ProDOS hard disk in slot 6
  (`.hdv` up to 32 MB)
- **On-screen menu** driven by a game controller: mount disks, assign slots,
  update firmware
- **Videx 80-column card** for the Apple ][+ (slot 3): `PR#3` and SoftCard CP/M
  in 80 columns. Framebuffer core only
- **Networking:** emulated Uthernet II through a USB Ethernet adapter, and a
  Super Serial Card modem bridge (Hayes AT commands over TCP)
- **Self-updating:** both the MCU firmware and the FPGA core update from a USB
  stick, staged and verified before anything is overwritten
- **New beam-accurate framebuffer core** (`_fb`): the main thing we want tested
- **Status LED** that reports health even when the MCU is wedged

Full list in `CHANGES.md`.

## Known limitations

- **Unfused boards lose USB-JTAG once flashed.** Expected; use the on-screen
  FPGA UPDATE menu for later FPGA updates.
- **An MCU firmware update doesn't reset the Apple II**; press RESET afterwards
  for a fresh boot. **An FPGA update resets the Apple II** like pressing RESET:
  software such as CP/M warm-starts without its sign-on banner. Power-cycle for
  a completely fresh boot.
- Some 8BitDo Bluetooth controllers connect then drop; wired XInput
  controllers are reliable.
- Hot-plugging USB devices into a busy hub is sometimes missed; power-cycle
  with everything plugged in.
- Windows flashing steps are unverified.
- Tang Nano 20K boards older than v3921 aren't supported (every publicly sold
  board is v3921 or later).

## Reporting problems

That's the point of this release. Please include the **status LED behaviour**
and the **`eFuse state:` line** the flashing tool prints; `INSTRUCTIONS.md`
lists the rest. File issues at
https://github.com/a2fpga/a2fpga_core/issues.

Built from `@RELEASE_COMMIT@`.
