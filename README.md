# A2FPGA Multicard Core

<!-- markdownlint-disable MD033 -->
[<img src="https://devin.ai/assets/askdeepwiki.png" alt="Ask DeepWiki" height="20"/>](https://deepwiki.com/a2fpga/a2fpga_core)
<!-- markdownlint-enable MD033 -->

Multicard core for A2FPGA Apple II FPGA co-processor cards.

The A2FPGA consists of an Apple II peripheral card PCB that can be installed in any Apple II 
slot (slot-7 recommended) that interfaces a modern FPGA to the Apple II bus. The
FPGA interfaces with the Apple II bus to capture all accesses to display memory
in order to drive a 480p HDMI display (1080p over USB-C DisplayPort on the newer
A2Mega and A2P25 boards) as well as providing the functionality of a number of
popular peripheral cards in a single Apple II slot.  The A2FPGA
has been tested with Apple II, II+, //e, and IIgs models.

> **Contributing with AI coding agents:** This project is organized to make authoring
> contributions with agentic coding tools (Claude Code and similar) easy. Clone the repo, start
> your agent **in the top-level project directory**, and run `/setup` (or ask it to set up the
> build environment). See **[AGENTS.md](AGENTS.md)** and the **[docs wiki](docs/README.md)**;
> first-time toolchain setup is in **[docs/getting-started.md](docs/getting-started.md)**.

Basic functionality provided:

- Digital video output supporting all Apple II, //e, & IIgs display modes: 720x480 HDMI on the
  Tang Nano 20K cards, 1080p USB-C DisplayPort on the A2Mega and A2P25

- Mockingboard sound compatibility

- Synetix SuperSprite and Ciarcia EZ-Color TMS9918a compatibility

- Super Serial Card compatibility communications over USB for ADTPro

- On the cards with a coprocessor (A2N20v2-Enhanced, A2Mega, A2P25): Disk II and ProDOS hard
  disk emulation from disk images, Uthernet II networking, IIgs Ensoniq sound, and an
  on-screen menu

Which of these a given card carries depends on the size of its FPGA; see
[Current boards](#current-boards) and the [board matrix](docs/boards.md).

## Current boards

| Board | FPGA module | Display | Coprocessor | Status |
|---|---|---|---|---|
| [A2N20v2](boards/a2n20v2/) | Tang Nano 20K | HDMI 720x480 | none | **Released**, recommended for most users; available from [ReActiveMicro](https://www.reactivemicro.com/product/a2fpga-multicard/) |
| [A2N20v2-Enhanced](boards/a2n20v2-Enhanced/) | Tang Nano 20K (same card as the A2N20v2) | HDMI 720x480 | the Tang Nano's BL616 MCU | **Beta** build for the A2N20v2 card |
| [A2Mega](boards/a2mega/) | Tang Mega 60K or 138K SOM | USB-C DisplayPort 1080p | ESP32-S3 | **Release candidate testing** (board revision 1.0a5); not yet released |
| [A2P25](boards/a2p25/) | Tang Primer 25K | USB-C DisplayPort 1080p | ESP32-S3 | **Release candidate testing** (board revision displayport2); not yet released |

The A2Mega and A2P25 are described under
[A2Mega and A2P25](#a2mega-and-a2p25-release-candidate-testing) below. Earlier development
boards (A2N9, A2N20v1) and the A2N20v2-GS build are kept under
[boards/deprecated/](boards/deprecated/README.md).

There are several models of A2FPGA cards that are designed to use different types
of FPGAs from different manufacturers such as Gowin or Xilinx. For ease of design
and manufacturing as well as cost and availability, these have primarily focused 
on using inexpensive FPGA modules such as the Tang Nano 20K that are readily
available from AliExpress or Amazon in quantity and often at prices less than
the FPGA chip alone would cost from a distributor.  These modules have the added
benefit of providing easy USB-based programming.

For enthusiasts looking for an assembled, programmed, and tested A2FPGA board
that is pre-populated with a Tang Nano 20K FPGA module, we have partnered with 
[ReActiveMicro](https://www.reactivemicro.com/product/a2fpga-multicard/) to make the A2N20v2 card available
for easy purchase.

Schematics and Gerbers are available for some of the A2FPGA board models in
other repos in the A2FPGA org and some boards may be available from time to time
on Tindie and eBay.

## Getting Started

> **IIgs users please note:** the released A2N20v2 build displays all IIgs video modes but does
> not provide Ensoniq sound. Ensoniq audio is in the
> [A2N20v2-Enhanced](boards/a2n20v2-Enhanced/) build, which is a beta and not an official
> release, and on the A2Mega and A2P25, which are in release candidate testing.

These instructions are for the released A2N20v2 card. The A2N20v2-Enhanced, A2Mega and A2P25
each have their own flashing procedure in their board README.

You will need the following:

- A2FPGA Apple II Fpga Co-Processor Card, A2N20 versions 2 recommended.
    - The A2N20 card uses the [SiPeed Tang Nano 20K FPGA Developer Board](https://wiki.sipeed.com/hardware/en/tang/tang-nano-20k/nano-20k.html)
    - Cards purchased from [ReActiveMicro](https://www.reactivemicro.com/product/a2fpga-multicard/) will come fully programmed with the Tang Nano FPGA module installed and should be ready for use unless the FPGA bitstream needs to be updated.

- To update the bitstream on the A2FPGA, the most convenient way for Mac and Linux users is to use [OpenFPGALoader](https://github.com/trabucayre/openFPGALoader)
    - Mac users with [Homebrew](https://brew.sh/) can just type `brew install openfpgaloader` in the Terminal to install it
    - Use OpenFPGALoader to program the correct bitstream for your board.
    - For the updating A2N20v2 using OpenFPGALoader, do the following:
        - Download the [a2n20v2.fs](boards/a2n20v2/impl/pnr/a2n20v2.fs) bitstream file by right-clicking on the link and choosing *Save Link As...*
        - Open the Mac Terminal or Linux shell and `cd` into the directory where you've saved the `a2n20v2.fs` file
        - Make sure you've connected the Tang Nano 20K module via USB-C to your Mac or Linux computer
        - Run `openfpgaloader -b tangnano20k -f a2n20v2.fs`

- For updating the bitstream with the Gowin Programmer, or for rebuilding or developing the A2FPGA project, you will need the Gowin EDA IDE, which is available for **Windows, Linux, and macOS**. Download links and the recommended/known-good version are tracked in [tools/README.md](tools/README.md#getting-the-software) (the single source of truth for toolchain setup; Sipeed also mirrors the [Windows and Linux](https://dl.sipeed.com/shareURL/TANG/gowin_ide) builds). The Gowin Programmer used below ships in the EDA package on all three platforms. macOS users who want to build from the command line also need a one-time CLI patch — see [docs/setup-gowin-cli.md](docs/setup-gowin-cli.md).
    - For updating the *A2N20v2* card using the Gowin Programmer from the above downloads, do the following:
        - Download the [a2n20v2.fs](boards/a2n20v2/impl/pnr/a2n20v2.fs) bitstream file by right-clicking on the link and choosing *Save Link As...*
        - Attach a USB cable from your computer to the Tang Nano 20K USB-C socket
        - Launch the Gowin Programmer. The *Cable Setup* dialog will appear and should detect the USB cable and the Tang Nano 20K device.  The FPGA will appear in the device list as *GW2AR-18C*.
        - If any device appears in the device list with anything other than *GW2AR-18C* then click on it and hit the *Delete Device* button.  If there no devices after doing this, click *Scan Device* and it will say *Multi-device found*, select *GW2AR-18C*.
        - Right click on the device and select *Configure Device*
        - Select *External Flash Mode*, choose *Generic Flash* in *External Flash Options*, leave address at *0x000000*. Select the `a2n20v2.fs` file in *Programming Options File Name*. Hit *Save*.
        - Hit *Program/Configure*.  It will program the device.

Install the A2FPGA card into any slot in your Apple II or //e.  IIgs users with ROM 00/01 models will need to install the card in slot 3.  Please note that
the default configuration assumes that slots 4 and 7 are empty as it uses
the memory addresses for these to support Mockingboard and
SuperSprite software.  If you are using a build that provides Super Serial Card support, you'll need Slot 2 empty as well.  If you already have cards in those slots and plan to
continue using them, you'll need to build a version of the Multicard core with
those cards disabled (the slot table is `hdl/slots/slots.hex`; the cards are instantiated in
the board's `top.sv`).

### Using the A2N20 Version 2
(Current version, recommended for most users)

- Compatible with the II, II+, //e, and IIgs
- Supports 40/80 column text, lo-res, double lo-res, hi-res, double hi-res, and super-hires graphics
- For use with a IIgs, set DIP switch 4 to on.  For all other models, DIP switch 4 must be off.
- Provides video and sound output as well as providing Supersprite compatibility
- Uses the larger [Tang Nano 20K](https://wiki.sipeed.com/hardware/en/tang/tang-nano-20k/nano-20k.html)
- Delays Apple startup until power-up initialization of FPGA is complete (optional)
- Compatible with most HDMI television sets and monitors
- Not compatible with HDMI-to-DVI converters
- Recommended for all users/models
- General Availability - contact [ReActiveMicro](https://www.reactivemicro.com/product/a2fpga-multicard/) to order

The A2N20v2 has a 4-switch DIP switch that controls the following settings:

1. Enable Scanline effect when set to on
2. Enable Apple II speaker sounds via HDMI when set to on
3. Power-on-Reset Hold - Delay Apple II start-up until FPGA is initialized and running
4. Apple IIgs - Set to on when installed in an Apple IIgs

For ROM 00/01 IIgs models (such as the Woz edition), the A2N20v2 must be placed in Slot 3.  For ROM 03 models, it should work in any slot. This is because it requires the M2B0 signal which is only present in Slot 3 of the original IIgs models, but which is present in slots 1-6 of the ROM 03 model. 

**Troubleshooting — intermittent boot or disk failures:** if the card boots unreliably, drops to the monitor after stepping the drive, or shows disk read/write errors, measure your Apple II's 5 V rail under load before suspecting the gateware. A supply that has drifted or is out of trim — even a modern replacement — can sit near 4.75 V, which is low enough to cause marginal bus sampling and present exactly like an intermittent gateware bug. Aim for ~5.05 V; many supplies have a trim potentiometer for this.

[A2N20v2 Board Support Project (Schematics, Project Files)](boards/a2n20v2/)

### Work-in-progress A2N20v2 variants

One variant of the A2N20v2 is under active development — it may be what you're looking for if
you want the newer features, with the usual work-in-progress caveats:

- **[A2N20v2-Enhanced](boards/a2n20v2-Enhanced/)** — uses the Tang Nano 20K's on-board BL616 MCU as a coprocessor
  (USB host, disk images from a USB stick, on-screen menu, networking, self-update) and the
  GS-specific build features: Ensoniq DOC audio with its wavetable in SDRAM and, in its
  framebuffer build, a framebuffer so games that use beam-racing techniques display correctly.

It is a beta, not an official release; see its README for current status. The earlier
A2N20v2-GS build and the A2N9 / A2N20v1 development boards are kept under
[boards/deprecated/](boards/deprecated/README.md).

## A2Mega and A2P25 (release candidate testing)

Two newer cards are in release candidate testing. Both replace HDMI with a 1080p USB-C
DisplayPort (Alt Mode) output, add external memory for a framebuffer, and carry an ESP32-S3
coprocessor that provides the on-screen menu, disk image serving, networking, WiFi (telnet
and FTP), and flashing of the FPGA. Both detect a IIgs on the bus by themselves; there is no
DIP switch. They share one ESP32 firmware tree
([boards/a2mega/src/a2fpga_esp32/](boards/a2mega/src/a2fpga_esp32/)) and the DisplayPort core
in [hdl/displayport/](hdl/displayport/).

- **[A2Mega](boards/a2mega/)** — a carrier for the Sipeed Tang Mega SOM, with either the 60K
  (GW5AT-60) or the 138K (GW5AST-138) module; each has its own project (`a2mega.gprj`,
  `a2mega_138B.gprj`). The release candidate is board revision **1.0a5**, which adds a PSRAM
  that holds the framebuffer, the Apple memory shadow and the Ensoniq wavetable. Both builds
  carry Apple II / //e / IIgs video including Super Hi-Res, Ensoniq DOC sound, Disk II, a
  ProDOS / SmartPort hard disk and Uthernet II; the 138K build adds SuperSprite, Mockingboard
  and the Super Serial Card, and can optionally take over the IIgs CPU socket as a 65C816
  accelerator.

- **[A2P25](boards/a2p25/)** — built around the Tang Primer 25K (GW5A-25) with a 64 Mbit
  HyperRAM. The release candidate is board revision **displayport2**. The FPGA is too small
  to hold everything at once, so there are two builds from one source: `a2p25.gprj` for the
  IIgs (Super Hi-Res, Ensoniq DOC sound, Mockingboard) and `a2p25_ii.gprj` for the Apple II,
  II+ and //e (SuperSprite, Videx 80-column, Mockingboard). Both carry Disk II, a ProDOS hard
  disk and Uthernet II.

These boards are **not yet released**: the hardware is in the hands of testers, the committed
bitstreams are test builds, and details may still change before release. Only the release
candidate board revisions are supported by the files in this repository. Each board's README
has its current status, build and flashing instructions; **[docs/boards.md](docs/boards.md)**
has the full board matrix (chip, memory, cards, status).

## Apple II Graphics over HDMI and DisplayPort

The Multicard core provides a digital video output of the Apple II, //e, and IIgs
display.  It supports 40 and 80 column text as well as lo-res, hi-res, double-hires, double-lores, and
super-hires graphics modes.  The Tang Nano 20K cards output 720x480 over HDMI, described
below; the A2Mega and A2P25 output 1080p over USB-C DisplayPort from a framebuffer (see
[docs/video-pipeline.md](docs/video-pipeline.md)).

The Multicard code has a custom graphics pipeline that attempts to provide
accurate Apple II artifacts, leveraging insights from many of the other
Apple II FPGA cores as well as MAME and AppleWin, but in an entirely new
codebase.  Even 40 years later, getting Apple II artifacts right remains
a challenge, but we've been able to achieve very good results comparable
to other implementations.

The A2FPGA uses the 720x480 HDMI resolution, centering the Apple II 280/560
horizontal resolution and doubling the 192 vertical lines. The goal of the
display implementation is to not do any blurring or pixel interpolation
of the display output, so the result is that the display is slightly
stretched horizontally on a modern widescreen HDMI display.  For the IIgs
320/640 by 240 super hires modes, the display is once again centered
and vertically line-doubled within the 720x480 HDMI display area. Many
monitors and TVs have a "4:3 mode" in their settings that will give you a more
faithful aspect ratio if desired.

By default, a scanline effect is provided that dims alternating lines
to create a CRT-like display appearance.  This can be enabled or disabled on the
A2N20 card using DIP switch 1.  

## SuperSprite

The [SuperSprite](https://archive.org/details/CreativeComputing.2-1984_A_New_Way_To_Do_Graphics_On_The_Apple)
was introduced in 1984 by Synetix and is one of the more rare Apple II cards.
The SuperSprite used the TMS9918a Video Display Processor, which was originally
created for the TI 99/4A home computer and was also used within a number of
other computers and video games, ranging from MSX computers to the ColecoVision.
Synetix used the video overlay capabilities of the TMS9918a to let sprite
graphics sit over the Apple II display.  The basics of using a TMS9918a in the
Apple II had been demonstrated by Steve Ciarcia in a Byte magazine article he
published in August of 1982 titled ["High-Resolution Sprite-Oriented Color
Graphics"](https://archive.org/details/byte-magazine-1982-08/page/n57/mode/2up).
The SuperSprite used the same memory-mappings as the Ciarcia design while adding
an AY-3-8910 sound chip as well as a TMS5220 voice processor.

The Multicard core uses the [F18a TMS9918a](https://github.com/dnotq/f18a) core to
provide sprite graphics which are overlayed on top of the Apple II display.  It is
designed to be compatible with the Synetix SuperSprite as well as Steve
Ciarcia's EZ-Color card.  SuperSprite compatibility includes AY-3-8910 sound
although TMS5220 voice support is not currently implemented.

By default, the Multicard core emulates a SuperSprite card in slot 7 although the A2FPGA
card can physically be in any slot.  The slot configuration is set in
`hdl/slots/slots.hex`, or from the on-screen menu on the cards that have one.

## Mockingboard

The [Mockingboard](https://en.wikipedia.org/wiki/Mockingboard) was the most
popular sound card for the Apple II.  It uses a pair of
[AY-3-8910](https://en.wikipedia.org/wiki/General_Instrument_AY-3-8910) sound
chips controled by two [6522
VIA](https://en.wikipedia.org/wiki/MOS_Technology_6522) interface chips to
enable a wide variety of sound effects and musical playback.

The Multicard core implements support for the Sweet Micro Systems Mockingboard,
providing stereo output over HDMI.  Voice support is not currently provided as
there is no FPGA core yet available for the [Votrax
SC-01](https://en.wikipedia.org/wiki/Votrax) used on the Mockingboard.

By default, the Multicard emulates a Mockingboard in slot 4 although the A2FPGA
card can physically be in any slot.  Slot position is set in `hdl/slots/slots.hex`, or
from the on-screen menu on the cards that have one.

## Apple II and IIgs Sound

Apple speaker sounds are generated by the core and played over the HDMI
(or DisplayPort) audio.  If used with the Mockingboard or Supersprite sound generation, the results are
mixed together.

Apple II sound can be enabled or disabled on the A2N20 card using DIP switch 2.

Apple IIgs sound is provided through an implementation of the IIgs sound GLU and
the Ensoniq 5503 DOC chip, with the wavetable held in the card's external memory.
It is in the A2N20v2-Enhanced, A2Mega and A2P25 (IIgs variant) builds; the released
A2N20v2 build does not include it.

## Super Serial Card

The Multicard implements Super Serial Card-compatible serial communications over
USB to a host computer.  This is compatible with [ADTPro](https://adtpro.com/)
and can bootstrap from it.

By default, the Multicard emulates a Super Serial Card in slot 2 although the A2FPGA
card can physically be in any slot.  Slot position is configurable in the
software.  The Super Serial Card is not in every build: see the card table in
[docs/boards.md](docs/boards.md#which-cards-each-board-carries).

## Code Organization

Specific cards are provided as distinct projects under the [boards/](boards/) subdirectory.  Each
board configuration has a specific subdirectory that includes its project file as well as any
project-specific code or resources.  Synthesis and PnR output is also in these subdirectories.

Common code is in the [hdl/](hdl/) subdirectory and includes all of the Verilog, SystemVerilog, and
VHDL code for the A2FPGA codebase that is portable across FPGA hardware.

Coprocessor firmware and Apple II-side sources live under each board's `src/` directory:
[boards/a2n20v2-Enhanced/src/](boards/a2n20v2-Enhanced/src/) (BL616 MCU firmware and the CardROM
6502 source) and [boards/a2mega/src/](boards/a2mega/src/) (the ESP32-S3 firmware shared by the
a2mega and the a2p25; see [boards/a2p25/src/README.md](boards/a2p25/src/README.md)). The earlier on-FPGA PicoRV32 soft core (PicoSoC) and its firmware have been
removed; see [boards/a2n20v2-Enhanced/src/README.md](boards/a2n20v2-Enhanced/src/README.md).

## Credits

The A2FPGA core was principally coded by [Ed Anuff](https://github.com/edanuff).  Research, design, documentation,
and extensive testing provided by [Joshua Norrid](https://github.com/jnorrid). Advice and testing was provided by
[JB Langston](https://github.com/jblang) and [Hans Hübner](https://github.com/hanshuebner) as well as Henry Courbis from 
[ReactiveMicro.com](https://www.reactivemicro.com/).

The Multicard core draws from a number of other open source FPGA cores, including:

- Matthew Hagerty's [F18a TMS9918a](https://github.com/dnotq/f18a) core and
    - [Felipe Antoniosi's port of the F18a to the Tang Nano 9K](https://github.com/lfantoniosi/tn_vdp)

- [MiSTer FPGA Apple IIe core](https://github.com/MiSTer-devel/Apple-II_MiSTer), leveraging:
    - [Stephen A. Edwards' original Apple II core](http://www.cs.columbia.edu/~sedwards/apple2fpga/)
    - [Szombathelyi György's revised Apple //e core](https://github.com/gyurco/apple2efpga)
    - [Alan Steremberg's Verilog port of the MiSTer core](https://github.com/alanswx/Apple-II-Verilog_MiSTer)

- [Sameer Puri's HDMI core](https://github.com/hdl-util/hdmi)

- [MikeJ & Sorgelig's YM2149 core](https://github.com/MiSTer-devel/Apple-II_MiSTer/blob/master/rtl/mockingboard/YM2149.sv)

- [Gideon Zweijtzer's 6522 core](https://github.com/mist-devel/plus_too/blob/master/via6522.vhd)

- [Gary Becker's 6551 core](https://github.com/MiSTer-devel/CoCo3_MiSTer/blob/master/rtl/UART_6551/uart_6551.v)

- [Claire Xenia Wolf's PicoRV32 and PicoSoC](https://github.com/YosysHQ/picorv32) and
    - [Lawrie Griffiths' example of running PicoSoC from BRAM](https://github.com/lawrie/pico_ram_soc)

- [Adam Gastineau's SDRAM controller core](https://github.com/agg23/sdram-controller)

None of this possible without Jim Sather's Understanding the Apple IIe and
Winston D. Gaylor's The Apple II Circuit Description.

All of this is an homage to Steve Wozniak for creating the Apple II as well as
to the great chip designers of the 8-bit era, such as Karl Guttag who designed the 
TI9918a video processor at Texas Instruments which was used by the SuperSprite card,
the emulation of which was the original impetus for this project. 

## License(s)

A2FPGA is an open source hardware project, and the A2FPGA Multicard Core
gratefully leverages the work of other open source authors. Licensing is
layered — see [LICENSE](LICENSE) for the details:

- Code written for this project is made available under the **MIT License**,
  and those individual files may be reused elsewhere under MIT terms.
- Code from other authors retains its original license, stated in each
  file's header. Several cores (the VIA 6522, TMS5220, audio IIR filter,
  the 65C816 CPU core, and the AppleWin-derived disk code) are licensed
  under the **GNU General Public License** (see [LICENSES/](LICENSES/)).
- Because every board's logic design incorporates GPL-licensed cores, each
  complete bitstream (and the MCU firmware images that include the
  AppleWin-derived GCR codec) is a combined work conveyed under the
  **GPL v3**. This repository is the corresponding source.

If reusing any code from this project, please check the header of each file
you take to confirm that your intended usage is covered by its license.

## Contact

[info@a2fpga.com](mailto:info@a2fpga.com)
