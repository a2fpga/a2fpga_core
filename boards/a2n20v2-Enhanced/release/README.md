# a2n20v2-Enhanced release bundle

Source of truth for the downloadable release `.zip`. Run
[`build-release.sh`](build-release.sh) to assemble one.

```bash
boards/a2n20v2-Enhanced/release/build-release.sh            # dated today
boards/a2n20v2-Enhanced/release/build-release.sh 08-01-2026 # explicit date
DRY_RUN=1 boards/a2n20v2-Enhanced/release/build-release.sh  # check inputs only
```

Output lands in `releases/` (gitignored — bundles are GitHub release assets,
not repo content).

## Layout

| Path | What |
|---|---|
| `build-release.sh` | The assembler. Collects artifacts, derives the `.bin`s, substitutes the date, checksums, zips. |
| `bundle/` | Everything shipped as text: `INSTRUCTIONS.md`, `UPGRADING.md` (one-page guide for 2024-firmware owners), `CHANGES.md`, `CLAUDE.md`, and the `.claude/skills/` agents get. Edit these, not the generated copy. |
| `RELEASE-NOTES.md` | The GitHub release page text. Not shipped in the zip; the builder writes a dated copy next to it (`<name>-RELEASE-NOTES.md`) for `gh release create --notes-file`. |
| `SOURCES.md` | Provenance and licensing for the two recovery Stage 1 blobs. Copied into `recovery/`. |

`@RELEASE_DATE@` in any `bundle/` file is replaced with the release date at
assembly time. The build fails if any placeholder survives.

## Why the bundle ships what it does

**Two FPGA formats per core.** `.fs` is for `openFPGALoader` over USB JTAG.
`.bin` is for the card's own OSD **FPGA UPDATE** menu, read off a USB stick.
Unfused boards have no JTAG at all, so for them the `.bin` is the *only* way to
update the FPGA — a release shipping only `.fs` is unusable on that hardware.

The `.bin` is derived from the `.fs` by [`tools/fs2bin`](../../../tools/fs2bin),
which validates its output against exactly the checks
`firmware_host/fpgaupdate.c` makes before it will write flash (size, Gowin
`A5C3` sync word, IDCODE `0x0000081B`). A `.fs` is just ASCII bits with a
comment header, so packing them MSB-first reproduces the flash image.

> **Cross-checked against the toolchain.** For both cores, the `fs2bin` output
> is byte-identical to the `.bin` Gowin emits at `impl/pnr/` from the same
> build (checked Oct 31 2026 and again for the 12-06-2026 release).

**Two MCU builds.** `host` (recommended — gamepad, OSD menu, disk serving) and
`device` (JTAG+UART bridge with a developer CLI).

**Two recovery Stage 1 images.** Fused and unfused boards need different ones
and reject each other's, so `--install` must have both available to pick from.

## The thing most likely to bite you

Fused and unfused Tang Nano 20K boards need the firmware at **different flash
addresses**, and the wrong one fails silently — the write verifies byte-perfect
and the firmware never runs (status LED blue, then dark).

| Board | Firmware at | Because |
|---|---|---|
| Fused | `0x40000` | Sipeed's Stage 1 at `0x0` chain-loads it |
| Unfused | `0x0` | `friend_20k`, its only bootable Stage 1, has **no chain-loader** |

`a2n20-mcu-program --install` probes the eFuse state and handles this. Every
doc in `bundle/` must point at `--install` and never at a hand-picked
`--stage1`/`--stage2` pair. The 07-26-2026 bundle recommended
`--stage1 --stage2` "for both board types"; that is wrong, and it shipped.

Installing at `0x0` also replaces the FT2232 bridge, so unfused boards lose
`openFPGALoader` permanently and the USB-host build presents no USB device at
all. That is expected, not a fault — and it is why the `.bin` files matter.

## Before publishing

1. `shasum -a 256 -c SHA256SUMS` inside the unpacked bundle
2. Flash a **fused** board — firmware lands at `0x40000` and boots
3. Flash an **unfused** board — firmware lands at `0x0` and boots
4. Exercise the OSD **FPGA UPDATE** path with `fpga/*.bin`
5. Confirm `python3 mcu/a2n20-mcu-program --detect` runs from the unpacked
   bundle (it needs `bflb-iot-tool` on a Python **3.12 or older** venv —
   `telnetlib` was removed in 3.13 and the tool imports it)
