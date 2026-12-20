# A2P25 Card

> Status (2026-12-06): describes board revision **displayport2**, the release candidate
> (unreleased, boards on order). The gateware and firmware pin maps for it come from the ordered
> netlist and have **not run on hardware yet**. The design was proven on the previous
> revision, displayport1 (IIgs over DisplayPort 1080p with SHR and DOC audio, 2026-10-11),
> which this folder no longer supports: its last core is in the git history.

The A2P25 is the A2FPGA Apple II card built around the
[Tang Primer 25K](https://wiki.sipeed.com/hardware/en/tang/tang-primer-25k/primer-25k.html)
SOM (Gowin GW5A-LV25MG121). The current board revision, **displayport2**, has a 64 Mbit
HyperBus PSRAM (Infineon S27KL0642), an ESP32-S3 coprocessor on an 8-bit OSPI link, and a
USB-C DisplayPort Alt Mode output driven from the GW5A's hardened MIPI D-PHY used as a raw
serializer (4 lanes, RBR, 1080p) through an SN75DP130 retimer. Against displayport1 it adds a slot-power sense
with a hardware interlock on the bus drivers' output enable (the drivers cannot turn on with
the Apple off), a dedicated UART between the FPGA and the ESP32, and a full-speed USB PHY
(TUSB1106) for the ESP32 on the DisplayPort receptacle. It is unreleased and under development.

What the core carries on this board (decided in `hdl/a2p25_profile.vh`; the GW5A-25 is
logic-bound at ~97% CLS and 52/56 BSRAM):

- Apple II / //e / IIgs video including SHR, through a HyperRAM framebuffer scanned out at
  1080p over DisplayPort (`framebuffer_1080p` + the shared `hdl/displayport` core)
- IIgs Ensoniq DOC in the fabric (`doc5503_pipelined`, wavetable in HyperRAM behind a fetch
  cache at the arbiter's top priority)
- Disk II (slot 5) and ProDOS hard disk (slot 6) images served by the ESP32
- IIgs autodetect on the bus; the Apple's reset is held by the ESP32 until media is mounted
- Mockingboard (slot 4) and Uthernet II (slot 3, ESP32 WiFi bridge, or a CDC-ECM/NCM
  USB-Ethernet adapter on USB1) since the 2026-11-15
  BSRAM pass (`docs/RESOURCE_AUDIT.md` §8)
- Off: SuperSprite (16 BSRAM + ~5k logic, does not fit), Super Serial Card (no room in the
  device; the board has the UART pins for it)

## Building and flashing

```bash
tools/build.sh a2p25                    # a2p25.gprj: the IIgs variant (default)
GPRJ=a2p25_ii.gprj tools/build.sh a2p25 # a2p25_ii.gprj: the Apple II / II+ / //e variant
tools/flash.sh a2p25                    # through the on-board ESP32-S3 (openFPGALoader -c esp32s3)
```

The two full-core projects build from one source; `hdl/a2p25_profile.vh` holds the difference.
`a2p25_ii.gprj` drops the IIgs-only functions (Ensoniq DOC, Super Hi-Res) and adds SuperSprite
and the Videx 80-column card. Both run the same ESP32 firmware.

The board has two bench projects beside the cores: `a2p25_dp_test.gprj` (DisplayPort
colorbars) and `a2p25_psram_test.gprj` (the HyperRAM eye-scan test at CK 108 MHz with device
detection, for the Xccela second source). Pass
`GPRJ=<file>` to `tools/build.sh` and `tools/flash.sh` for those; both refuse to guess.
Build with `bit_security 0` as every GW5A project here does (see `docs/gotchas.md`).

## ESP32-S3 coprocessor

The board runs the **shared a2mega ESP32-S3 firmware** (`boards/a2mega/src/a2fpga_esp32/`)
built as board revision 226 (`make BOARD_REV=226 DP_TEST=0 compile`; 225 is displayport1): USB-C PD and DP Alt Mode entry (FUSB302B, mux control, HPD
reconstruction from PD VDMs), the Enhanced feature set over the OSPI link (on-screen menu and
console, Disk II and HDD image serving, slot configuration, reset hold), WiFi with a telnet
console and FTP, and network bitstream streaming. Build and flash instructions:
docs/ESP32_FW_A2P25.md; the feature port's status:
docs/ESP32_FEATURE_PORT.md (P1–P4 verified 2026-10-12). Storage is
the ESP32's LittleFS plus USB mass storage on the ESP32's own USB port; there is no SD card.

## Documentation

- [Project documentation wiki](../../docs/README.md) — Gowin CLI setup, architecture, conventions, gotchas
- [Agent & contributor guide](../../AGENTS.md)
- [src/README.md](src/README.md) — points at the shared ESP32 firmware in `boards/a2mega/src/` (the previous revision's firmware was deleted 2026-10-25)
