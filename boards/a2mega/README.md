# A2Mega Card

> Status (2026-12-20): describes board revision **1.0a5**, the release candidate (unreleased;
> two SOM options). Earlier board revisions are not supported by the files in this folder.

The A2Mega is the A2FPGA Apple II card built around a Sipeed Tang Mega SOM on a carrier of
our own design. Two interchangeable SOMs are supported, each with its own project:

| SOM | Device | Project | Notes |
|---|---|---|---|
| Tang Mega 60K | GW5AT-LV60PG484AC1/I0 | `a2mega.gprj` | memory spine on the 1.0a5 PSRAM; the SOM's DDR3 is not used (no DDR3 IP in the build, its pins held idle); all cards except the Super Serial Card; audio output filter |
| Tang Mega 138K | GW5AST-LV138PG484AC1/I0 | `a2mega_138B.gprj` | all cards; memory spine on the 1.0a5 PSRAM; the 65C816 in-socket accelerator, which uses the SOM's DDR3 for its own memory (the expansion banks and banks E0/E1); its own DP SERDES IP generated in the IDE |

The board's one external port is USB-C: 4-lane DisplayPort Alt Mode (2 lanes used, HBR,
1080p), USB 2 to the ESP32, and USB-PD, with a TUSB1046A redriver and a FUSB302B PD
controller managed by the ESP32. There is no SD card and no USB-A port; storage and input go
through the ESP32.

**Memory.** Both cores are built on the *PSRAM spine* (`A2MEGA_PSRAM_SPINE`, set in
`hdl/a2mega_60b_defines.v` and `hdl/a2mega_138b_defines.v`): the framebuffer, the Apple memory
shadow and the Ensoniq sound RAM live in the carrier's PSRAM (U10, an APS6408L Xccela part on
the 1.0a5 cards), reached through the shared `hdl/hyperram/` controller at 108 MHz with no
clock-domain crossing, the same arrangement as the a2p25. The DDR3 on the SOM is no longer
the core's memory: the 60K build leaves it out altogether (`A2MEGA_NO_DDR3`), and the 138K
build uses it only as the 65C816 accelerator's memory. The DDR3 spine of earlier board
revisions is still in `hdl/top.sv` behind `ifndef A2MEGA_PSRAM_SPINE`, but no project here
builds it.

What the core carries (decided in `hdl/a2mega_profile.vh` and per die in `dp_test_die_pkg`):
Apple II / //e / IIgs video including SHR through `framebuffer_1080p` and the shared
DisplayPort core; the IIgs Ensoniq DOC in the fabric with its wavetable in the PSRAM (pipelined
DOC); Disk II (slot 5), ProDOS hard disk (slot 6) and Uthernet II (slot 3, bridged to WiFi);
SuperSprite and Mockingboard; on the 138K also the Super Serial Card; IIgs autodetect on the
bus; on the 138K, optionally, the IIgs's own CPU socket.

## Building and flashing

```bash
GPRJ=a2mega.gprj      tools/build.sh a2mega     # 60K SOM
GPRJ=a2mega_138B.gprj tools/build.sh a2mega     # 138K SOM
GPRJ=a2mega.gprj      tools/flash.sh a2mega     # to SPI flash; --sram for a volatile test load
```

`GPRJ=` is required: the board has several projects (the two cores, the `a2mega_dp_test*.gprj`
colorbars benches and `a2mega_psram_test*.gprj` memory tests for each die, `flash_rescue*.gprj`). Flashing goes through the ESP32-S3's USB
JTAG bridge (`openFPGALoader -c esp32s3`); the GW5A rules (SecurityBit off in every project, a
500 kHz flash phase, bulk-erase first when the board's state is unknown) are in
`docs/gotchas.md` and applied by `tools/flash.sh`. Every a2mega build is held to the timing
policy in docs/timing_round2.md: no re-rolls, +0.5 ns on every clock,
three clean rolls of the final source. Over the network, the ESP32 can stream a bitstream to
the FPGA (`tools/fpga_stream.py`, port 2323) and reload it from the telnet console. The
consoles themselves (serial CLI, the **key-driven** telnet console, FTP, port 2323) are in
docs/ESP32_CONSOLE.md; read it before typing at port 23.

## ESP32-S3 coprocessor

The on-board ESP32-S3 runs the shared firmware in [`src/a2fpga_esp32/`](src/a2fpga_esp32/)
(`make compile` with `arduino-cli`; `BOARD_REV=105` for this board), which also serves the
a2p25. It owns the USB-C PD / Alt Mode policy and HPD, the JTAG bridge and the FPGA updater,
and the a2mega port of the a2n20v2-Enhanced feature set over the 8-bit OSPI link
(docs/ESP32_ENHANCED_PORT.md, docs/ESP32_OSPI_DESIGN.md):

- on-screen menu and console, also mirrored on a telnet console over WiFi (shown by the
  Apple II text renderer through video bank 1; an OSD overlay renderer, `A2MEGA_OSD_OVERLAY`,
  remains as a bring-up fallback)
- Disk II (.nib/.dsk/.do/.po/.2mg) and ProDOS hard disk (.hdv/.po/.2mg) image serving, with a
  file picker; images live on the ESP32's flash filesystem and arrive by FTP (the board has no SD card)
- four hard disk units, and volumes past 32 MB (up to 2 GiB), for GS/OS: the hard disk card speaks SmartPort
  (checked on hardware under GS/OS: large volumes 2026-12-13, unit 3 2026-12-16; unit 4 simulated only; see
  [peripheral-cards.md](../../docs/peripheral-cards.md#prodos-hard-disk--hddsv))
- Uthernet II (W5100) networking: the FPGA emulates the W5100 in MACRAW mode and the ESP32
  bridges frames to WiFi with MAC NAT (`wifi.txt` on the filesystem: SSID, password, optional
  static address) or, when a CDC-ECM/NCM USB-Ethernet adapter is plugged into the USB-C port,
  to the wire (the adapter also gives the ESP32 a wired address for telnet/FTP; checked on
  hardware 2026-12-20 with an RTL8153 and an AX88179B, both in ECM mode, ESP32 side only; NCM
  does not work yet, see the port notes)
- runtime slot configuration and the Apple II reset hold until media is mounted
- FPGA core self-update from a bitstream file, over JTAG to the config flash

Menu input from a USB gamepad, keyboard or remote on the USB-C port is the feature port's
item P2 (boards/a2p25/docs/ESP32_FEATURE_PORT.md),
verified on the a2p25.

## Documentation

- [Project documentation wiki](../../docs/README.md) — Gowin CLI setup, architecture, conventions, gotchas
- [Agent & contributor guide](../../AGENTS.md)
