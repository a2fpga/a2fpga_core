# A2FPGA A2N20v2-Enhanced — EXPERIMENTAL Release @RELEASE_DATE@

> ## ⚠️ THIS IS AN EXPERIMENTAL RELEASE
>
> This build exists so you can try new features early and tell us what breaks.
> **It is not a production release.** Expect rough edges. Do not install this on
> a card you depend on working, unless you are comfortable reflashing it.
>
> Everything here can be undone — see [Reverting to stock](#reverting-to-stock)
> at the end. Recovery from a bad flash is always possible on this hardware.

**Release date:** @RELEASE_DATE@
**Applies to:** A2N20v2 card with a Sipeed Tang Nano 20K (this is the same
physical card as a standard A2N20v2 — "Enhanced" refers to the firmware, not
different hardware)

---

## Table of contents

1. [What's in this download](#whats-in-this-download)
2. [What you need](#what-you-need)
3. [Two rules before you start](#two-rules-before-you-start)
4. [Step 1 — Install openFPGALoader](#step-1--install-openfpgaloader)
5. [Step 2 — Install the MCU flashing tool](#step-2--install-the-mcu-flashing-tool)
6. [Step 3 — Flash the FPGA bitstream](#step-3--flash-the-fpga-bitstream)
7. [Step 4 — Flash the BL616 MCU firmware](#step-4--flash-the-bl616-mcu-firmware)
8. [Step 5 — First boot](#step-5--first-boot)
9. [Optional — Prepare a USB stick with disk images](#optional--prepare-a-usb-stick-with-disk-images)
10. [Updating later without a PC](#updating-later-without-a-pc)
11. [Reverting to stock](#reverting-to-stock)
12. [Troubleshooting](#troubleshooting)
13. [Reporting problems](#reporting-problems)

---

## What's in this download

```
UPGRADING.md  One-page quick guide if you're coming from the 2024 firmware
fpga/       FPGA bitstreams — the Apple II hardware itself (.fs and .bin)
mcu/        BL616 microcontroller firmware (.bin) + the flashing tool
recovery/   Original factory BL616 firmware, for reverting
SHA256SUMS  Checksums for everything above
```

### Reading the filenames

Every file says on its face what it is, because once you copy them to a USB
stick they all sit in one flat list with no folders to tell them apart:

```
a2n20v2_enh-FPGA-fb-@RELEASE_DATE@.bin
└─ board ─┘ └kind┘ └v┘ └── release ──┘
```

| Part | Means |
|---|---|
| `a2n20v2_enh` | This board and firmware line (A2N20v2 "Enhanced") |
| `FPGA` / `MCU` | **Which half of the card it programs.** `FPGA` = the core. `MCU` = the BL616 microcontroller's firmware. |
| variant | `fb` or `base` for cores; `host` or `dev` (device/bridge) for MCU firmware |
| date | The release it came from |

**The `FPGA` / `MCU` word is the one to check before flashing anything.**
Both on-screen updaters list `.bin` files, so **FPGA UPDATE** and **FIRMWARE
UPDATE** each show the other's files too. Picking by that word is how you stay
out of trouble. (Choosing wrong is not dangerous — the updater validates and
rejects a file meant for the other half — but it wastes a trip to the machine.)

**Each FPGA core ships in two formats.** They are not alternatives to choose
between — they feed two different update methods:

| Format | Flashed with | Use when |
|---|---|---|
| `.fs` | `openFPGALoader`, over USB from a computer | Your board has a working USB-JTAG bridge |
| `.bin` | The card's own **FPGA UPDATE** on-screen menu, from a USB stick | Your board has no JTAG (all unfused boards), or you'd rather not use a computer |

If you only ever use `openFPGALoader`, you can ignore the `.bin` files. If
`openFPGALoader` can't see your board, the `.bin` files are how you update it.

### Which FPGA core should I flash?

Two cores are included. **Both have the same standard peripherals** — Super
Serial Card (slot 2), Uthernet II (slot 3), Mockingboard (slot 4), Disk II
(slot 5), ProDOS hard disk (slot 6), SuperSprite (slot 7). They differ in
how video and memory timing work, and in one card: **only the framebuffer
core has the Videx 80-column card** (Apple ][+, slot 3). The baseline core
has no FPGA memory left for it.

| File | What it is | Pick this if |
|---|---|---|
| `a2n20v2_enh-FPGA-fb-@RELEASE_DATE@.fs` | **Framebuffer core.** Video is rendered at true Apple II timing into a memory framebuffer, then read out to HDMI separately. Beam-racing software displays correctly, and timing jitter can't reach the screen. | **Start here.** This is the core this release exists to get tested, and the one with the most hours on it. |
| `a2n20v2_enh-FPGA-base-@RELEASE_DATE@.fs` | **Baseline core.** The conservative single-clock design. | The framebuffer core misbehaves on your setup, or you want a known-quantity reference to compare against. |

Both are safe to try, and you can switch between them freely by reflashing —
it takes about three minutes and nothing is lost.

### Which MCU firmware should I flash?

| File | What it is | Pick this if |
|---|---|---|
| `a2n20v2_enh-MCU-host-@RELEASE_DATE@.bin` | **USB-host firmware.** Runs standalone: USB gamepad, on-screen menu, disk images from USB/SD, Ethernet. No PC needed once flashed. | **Almost certainly this one.** This is what makes the card do anything interesting. |
| `a2n20v2_enh-MCU-dev-@RELEASE_DATE@.bin` | **Device/bridge firmware.** Turns the board into a JTAG+UART bridge with a developer CLI. No gamepad, no menu, no disk serving. | You are developing on the board and want the serial console. |

> If you flash the device firmware expecting a working card, you'll get a blank
> or garbage screen and no disks. That's not a bug — it's the wrong firmware for
> normal use.

---

## What you need

### Hardware

- A2N20v2 card with Tang Nano 20K
- **USB-C cable** to the Tang Nano 20K's **Debug** port (the USB-C port on the
  BL616 side). It must be a **data** cable — a charge-only cable will make the
  board appear completely absent, with no error message that explains why. This
  has bitten real users.
- **USB-C to USB-A hub** — the BL616 has one host port and you'll want a gamepad
  plus storage on it
- **XInput game controller** (8BitDo SN30 Pro or similar) — the on-screen menu's
  only input device
- **USB flash drive**, FAT32-formatted, MBR partition scheme — or a FAT32 SD card
  in the Tang Nano 20K's SD slot
- Optional: **USB 2.0 10/100 Ethernet adapter** (Realtek RTL8152) for Uthernet II

### Software

- `openFPGALoader` — installed in [Step 1](#step-1--install-openfpgaloader)
- Python 3 — installed in [Step 2](#step-2--install-the-mcu-flashing-tool)

---

## Two rules before you start

Read these. Both of them cause problems that look like dead hardware.

> ### Rule 1 — Never interrupt a flash.
>
> Writing the FPGA bitstream takes **2½ to 3 minutes** (about 4 with
> verification). There is no progress bar for long stretches. **Do not** hit
> Ctrl-C, close the terminal, or unplug the board because you think it's hung.
>
> A killed write leaves a partial bitstream that fails to configure at power-up,
> and because the flash pins are shared with JTAG, the failed boot loop holds
> those pins — so the programmer can no longer reach the flash at all. It looks
> permanently bricked. It isn't ([S2 recovery](#the-board-was-working-then-openfpgaloader-stopped-seeing-it)),
> but don't go there.

> ### Rule 2 — Never write to MCU flash address `0x0` with a generic tool.
>
> Do **not** use `make flash`, `BLFlashCommand`, BLDevCube, or any Bouffalo tool
> that writes to address `0x0`. Your board chain-boots from a signed bootloader
> at `0x0`; overwriting it with an unsigned image disables the board's USB JTAG
> and serial functions until factory firmware is restored.
>
> The included `a2n20-mcu-program` tool enforces correct addresses. Use it.

---

## Step 1 — Install openFPGALoader

`openFPGALoader` writes the FPGA bitstream. Pick your operating system.

### macOS

```bash
brew install openfpgaloader
```

If you don't have Homebrew, install it from [brew.sh](https://brew.sh) first.

Verify:

```bash
openFPGALoader --Version
```

### Linux

**Debian / Ubuntu:**

```bash
sudo apt install openfpgaloader
```

**Arch:**

```bash
sudo pacman -S openfpgaloader
```

**Fedora:**

```bash
sudo dnf copr enable mobicarte/openFPGALoader
sudo dnf install openFPGALoader
```

**Then set up USB permissions** (otherwise you must run everything as root):

```bash
sudo groupadd --system plugdev
sudo cp 99-openfpgaloader.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger
sudo usermod -aG plugdev $USER
```

The rules file ships with the openFPGALoader source; if your package didn't
install it, get it from
[the repository](https://github.com/trabucayre/openFPGALoader/blob/master/99-openfpgaloader.rules).
**Log out and back in** for the group change to take effect.

Verify:

```bash
openFPGALoader --Version
```

### Windows

> **⚠️ UNVERIFIED — needs a field test.** The Windows path below follows
> openFPGALoader's documented install plus the standard Zadig driver swap for
> FTDI-style JTAG. It has **not** been confirmed end-to-end on this specific
> board. If you run Windows, we would genuinely like to hear how this goes —
> corrections welcome.

Windows needs two things: the program, and a driver swap.

**1. Install the program via MSYS2**

1. Download and install MSYS2 from [msys2.org](https://www.msys2.org)
2. Open the **MSYS2 UCRT64** terminal from the Start menu
3. Install:

   ```bash
   pacman -S mingw-w64-ucrt-x86_64-openFPGALoader
   ```

4. Run `openFPGALoader` from that same UCRT64 terminal from now on.

**2. Swap the JTAG driver with Zadig**

Windows' default driver cannot be used by openFPGALoader. You must replace the
driver on the JTAG interface only.

1. Download Zadig from [zadig.akeo.ie](https://zadig.akeo.ie)
2. Connect the board's Debug port to your PC and power it normally
3. Run Zadig, then choose **Options → List All Devices**
4. In the dropdown, select the JTAG interface — it appears as
   **"JTAG Debugger (Interface 0)"** or similar. The board presents two
   interfaces.
5. Set the replacement driver to **WinUSB**
6. Click **Replace Driver**

> **Only replace Interface 0.** Interface 1 is the serial/UART interface —
> leave it alone. Replacing the wrong one costs you the serial console.

Verify (in the UCRT64 terminal):

```bash
openFPGALoader --Version
```

### Confirm the board is visible (all platforms)

**Connect the Debug port to your computer first, then power the board** — no
buttons held. (The order matters; see the callout in
[Step 3](#step-3--flash-the-fpga-bitstream).) Then run:

```
openFPGALoader -b tangnano20k --detect
```

You should see a Gowin device reported like this:

```
index 0:
	idcode 0x81b
	manufacturer Gowin
	family GW2A
	model  GW2A(R)-18(C)
	irlength 8
```

You'll usually also see two new serial ports appear (`usbserial` in the name on
macOS/Linux, two COM ports on Windows) — that's normal and confirms the board's
programmer is active.

If you get `unable to open ftdi device` or no device at all, stop here and see
[Troubleshooting](#troubleshooting) — flashing won't work until this does.

---

## Step 2 — Install the MCU flashing tool

The BL616 microcontroller is flashed with the included `a2n20-mcu-program`
script, which needs Python 3.

**1. Install Python 3.12 or older.** The Bouffalo flashing library imports
`telnetlib`, which was removed from Python in 3.13, so it installs fine on 3.13+
and then fails to run. If your system Python is newer, install 3.12 alongside it
and use the virtual-environment route below with `python3.12 -m venv .venv`.

- **macOS:** `brew install python3` (or from [python.org](https://python.org))
- **Linux:** `sudo apt install python3 python3-pip` (or your distro's equivalent)
- **Windows:** from [python.org](https://python.org) — **check "Add Python to
  PATH"** during installation

**2. Install the Bouffalo flashing library:**

```bash
pip install bflb-iot-tool
```

If `pip` isn't found, try `pip3` or `python3 -m pip install bflb-iot-tool`.
On Python 3.13 or newer, use the virtual environment below, built with
`python3.12`.

> On recent Linux distributions and Homebrew Python you may get an
> "externally-managed-environment" error. Use a virtual environment:
>
> ```bash
> python3.12 -m venv .venv
> ./.venv/bin/pip install bflb-iot-tool
> ```
>
> then run the tool with `./.venv/bin/python` instead of plain `python3`.

**3. Verify the tool runs:**

```bash
cd mcu
python3 ./a2n20-mcu-program --help
```

> If you see `ModuleNotFoundError: No module named 'serial'`, step 2 didn't take
> — the tool needs its dependencies even to print help. Re-run the `pip install`
> above, and if you used a virtual environment, run the tool with
> `./.venv/bin/python` instead of `python3`.

---

## Step 3 — Flash the FPGA bitstream

**Do this before the MCU firmware.**

> ### Connect first, *then* power on. The order matters.
>
> The board decides **at the moment it powers up** whether a computer is
> attached. Power up with your cable already connected and it presents a JTAG
> programmer, which is what flashing needs. Power up unattached and the card's
> own firmware claims the USB port instead — and plugging your computer in
> afterward will **not** undo that. The board will simply appear absent.
>
> This works whether or not our MCU firmware is already installed. If you've
> flashed this card before, you do **not** need to remove anything first.

1. Connect the board's **Debug** port to your computer with the USB-C cable
2. **Now** power the board — **do not hold any buttons**
3. From the unzipped release folder, run (substituting your chosen core):

**macOS / Linux:**

```bash
openFPGALoader -b tangnano20k -f --verify fpga/a2n20v2_enh-FPGA-fb-@RELEASE_DATE@.fs
```

**Windows (MSYS2 UCRT64 terminal):**

```bash
openFPGALoader.exe -b tangnano20k -f --verify fpga/a2n20v2_enh-FPGA-fb-@RELEASE_DATE@.fs
```

`-f` writes to the FPGA's SPI flash so the core survives power cycles.
`--verify` reads it back and confirms it.

> **This takes 3–4 minutes and will appear to stall. Let it finish.** See
> [Rule 1](#two-rules-before-you-start).

Wait for the write and verify to complete without errors. The MCU firmware is
not touched by this step.

---

## Step 4 — Flash the BL616 MCU firmware

### About "fused" and "unfused" boards — read this once

Tang Nano 20K boards come in two flavors depending on whether Sipeed burned
encryption keys into the BL616 at the factory. **The two are physically
identical — you cannot tell them apart by looking**, and both are common.

| | Fused board | Unfused board |
|---|---|---|
| Factory bootloader | Sipeed's signed image, works | Sipeed's signed image **fails to validate** |
| How it shows up on a PC | Two serial ports ("USB Debugger") | One port, "Bouffalo CDC DEMO" |
| Bootloader we install | `bl616_fpga_partner_20kNano.bin` | `friend_20k_bl616.bin` |

The difference matters more than it looks: **the two kinds need the firmware at
different flash addresses**, and the wrong address writes and verifies perfectly
while the firmware never runs.

| | Fused board | Unfused board |
|---|---|---|
| Firmware goes at | `0x40000` | `0x0` |
| Because | Stage 1 at `0x0` chain-loads it | `friend_20k` has **no chain-loader**, so `0x40000` is never reached |
| Keeps USB-JTAG? | Yes | **No** — firmware replaces the bridge |

**You do not need to know which one you have.** The `--install` option in
[Step 4b](#4b-flash-it) reads the chip's security state directly from its boot
ROM and writes to the address your board can actually boot from. The command is
the same either way. **Do not pick the address yourself.**

The tool prints its finding as it goes:

```
eFuse state: FUSED    boot_info=...
```

**Note that line.** It's the single most useful thing you can include in a bug
report — it tells us precisely what hardware you have.

> **Do not run `a2n20-mcu-program` with no arguments.** Its built-in help
> describes bare auto-detect as "recommended", but on an unfused board that mode
> takes a different path and overwrites the bootloader that provides JTAG — after
> which `openFPGALoader` can no longer reach your FPGA. Use the explicit commands
> in Step 4b instead. (Fused boards are unaffected, but there's no reason to find
> out the hard way.)

> **Boards older than v3921** (pre-dating the public release) have a hardware
> issue that blocks the FPGA↔MCU SPI link and need a capacitor desoldered. They
> are not supported by this release. Every publicly sold Tang Nano 20K is v3921.

### 4a. Put the board in ROM boot mode

The running firmware cannot reflash itself, so the board must be started in its
ROM bootloader:

1. **Disconnect** the USB cable from the board
2. **Press and hold** the **UPDATE** button — it's recessed, behind the HDMI
   connector
3. **Plug in** the USB-C cable to the **Debug** port while still holding UPDATE
4. **Release** UPDATE

The board now enumerates as a Bouffalo serial device:

| OS | Looks like | Find it with |
|---|---|---|
| macOS | `/dev/cu.usbmodem1101` | `ls /dev/cu.usbmodem*` |
| Linux | `/dev/ttyACM0` | `ls /dev/ttyACM*` |
| Windows | `COM7` | Device Manager → Ports (COM & LPT) |

> If you instead see **two** serial ports with `usbserial` in the name, the board
> booted normally rather than into boot mode. Redo the button sequence.

### 4b. Flash it

> ### ⚠️ Use `--install`. It picks the right address for your board.
>
> Tang Nano 20K boards come in two kinds — "fused" and "unfused" — and the
> firmware has to go to a **different flash address** on each. There is no
> single address that works on both, and the wrong one fails in the most
> unhelpful way possible: the write **verifies perfectly and the firmware still
> never runs.** The status LED goes blue at power-on, then off, and the card
> falls back to doing nothing. There is no error message.
>
> `--install` reads your chip's security state and writes to the address that
> your board can actually boot from. You do not need to know which kind you
> have, and you should not pick the address yourself.

**Flashing the MCU** (from the unzipped release folder) — same command for a
first install and for updates:

```bash
cd mcu
python3 ./a2n20-mcu-program --install \
    --firmware a2n20v2_enh-MCU-host-@RELEASE_DATE@.bin \
    --port /dev/cu.usbmodem1101 --non-interactive --verify-flash
```

Replace `/dev/cu.usbmodem1101` with your port from the table above (on Windows,
just `COM7`).

The tool prints an `eFuse state:` line telling you which kind of board you have.
**Write it down** — it decides how you'll update the FPGA in future, and it's
the first thing we'll ask for if you report a problem.

> **If your board is UNFUSED,** the firmware is installed at `0x0`, replacing
> the USB-JTAG bridge. Two consequences, both normal and permanent:
>
> - `openFPGALoader` will no longer see this board, and the card presents no USB
>   device to your computer at all. Nothing is broken.
> - Future **FPGA** updates use the on-screen menu instead of a PC: copy
>   `fpga/*.bin` to your USB stick and use **FPGA UPDATE** in the OSD menu. Use
>   the `.bin` file, not the `.fs`.
>
> The UPDATE button still works, so the MCU firmware can always be reflashed
> from a computer.

> **Always pass `--firmware` explicitly.** A bare `--stage2` with no
> `--firmware` defaults to the **device/bridge** build — you'd end up with a card
> that has no menu and serves no disks, and nothing would tell you why.

**Wait for a `flashed successfully` line and a matching `verified` line.** Which
ones you get depends on your board — both of these are success:

```
# FUSED board
[OK] Stage 1 flashed successfully (baud 2000000)
[OK] Firmware (Stage 2) flashed successfully (baud 2000000)
[OK] verified 308864 bytes at 0x40000 match the image
```

```
# UNFUSED board
[OK] Firmware flashed successfully (baud 2000000)
[OK] verified 308864 bytes at 0x0 match the image
```

**`0x0` is not an error.** On an unfused board that is the only address the
firmware can boot from.

The read-back verification is your only proof from the PC side. Once the host
firmware is running it presents no USB device at all, so there is nothing left
to query.

> It proves the bytes are **in flash** — not that they will **run**. Only the
> status LED in Step 5 confirms that.

---

## Step 5 — First boot

1. **Disconnect the board from your computer entirely.** The MCU firmware only
   starts when no computer is enumerating the BL616.
2. Install the card in the Apple II and power it on
3. Plug the USB hub into the Debug port, with the gamepad and USB stick attached

The status LED should go **green**. Press **SELECT** on the gamepad to open the
on-screen menu.

> **Plug order matters on the hub.** Devices already live on the hub when the
> board powers up are detected reliably; hot-plugging into a hub that already has
> live devices is sometimes missed. If a device isn't seen, power-cycle with
> everything already plugged in.

---

## Optional — Prepare a USB stick with disk images

You don't need this to confirm the card works, but you do need it to boot
anything.

1. Format a USB flash drive as **FAT32** with an **MBR** partition scheme
   (not GPT, not exFAT)
2. Copy your disk images anywhere on it
3. Plug it into the hub and use the on-screen menu to mount images

**Supported formats:**

| Slot | Formats |
|---|---|
| Disk II floppy (slot 5) | `.dsk`, `.do`, `.po`, `.2mg`, `.nib` — read **and** write |
| ProDOS hard disk (slot 6) | `.hdv` (up to 32 MB), `.po`, `.2mg` — read **and** write |

A FAT32 SD card in the Tang Nano 20K's own SD slot works the same way.

---

## Updating later without a PC

Once your board is running this firmware, **future updates need no computer at
all** — both halves of the card update from the USB stick.

### MCU firmware

1. Copy the new `mcu/*.bin` anywhere on the USB stick
2. Menu → **FIRMWARE UPDATE** → **CHOOSE FIRMWARE FILE (.BIN)**
3. It's staged and verified in the background — disks keep working. When it
   shows **READY**, choose **INSTALL NOW**
4. The screen freezes for about a minute while it writes. **Do not power off.**
5. The board restarts itself and the new firmware boots

### FPGA core

1. Copy the new `fpga/*.bin` anywhere on the USB stick — the **`.bin`**, not the
   `.fs`. The menu will reject a `.fs`.
2. Menu → **FPGA UPDATE** → choose the file
3. Same staged-and-verified flow, then **INSTALL NOW**
4. **Do not power off** while it writes. The screen blanks for 1–2 minutes
5. The new core loads and the Apple II is reset, the same as pressing RESET.
   Software that survives RESET (CP/M, for example) warm-starts without its
   sign-on banner. Power-cycle if you want a completely fresh boot

> **If your board is unfused, this is your only way to update the FPGA.** Those
> boards have no USB-JTAG once flashed, so `openFPGALoader` is not an option —
> which is why every release ships a `.bin` alongside each `.fs`.

The staging step fully verifies the file before overwriting anything, so a
corrupt or interrupted copy cannot damage your installed firmware. Only the
short install window is critical — and if power is lost there, the
UPDATE-button procedure in Step 4 always works.

---

## Reverting to stock

The `recovery/` folder contains the original factory BL616 firmware, so you can
put the board back the way it came.

Put the board in boot mode ([Step 4a](#4a-put-the-board-in-rom-boot-mode)), then:

```bash
cd mcu
python3 ./a2n20-mcu-program --stage1 \
    --port /dev/cu.usbmodem1101 --non-interactive --verify-flash
```

With no path given, `--stage1` reads the chip's security state and selects the
correct factory image automatically:

| Your board | Image restored | Why |
|---|---|---|
| **Fused** (most retail Tang Nano 20Ks) | `bl616_fpga_partner_20kNano.bin` | The boot ROM requires a signed image |
| **Unfused** | `friend_20k_bl616.bin` | These boards reject the signed image |

To also remove our FPGA core, flash any other A2FPGA bitstream over it with the
Step 3 command.

See `recovery/SOURCES.md` for where these files came from upstream and their
licensing.

---

## Troubleshooting

### Status LED decoder

The LED is driven by the FPGA, not the MCU, so it tells you the truth even when
the MCU is dead.

| LED | Meaning |
|---|---|
| Blue steady | Powered on; MCU hasn't communicated yet |
| Cyan | Firmware booting |
| Yellow | Looking for USB devices; nothing usable found yet |
| **Green** | **Normal operation** — USB device connected, data flowing |
| Magenta / white | Firmware self-update copying / verified |
| Red steady | MCU reported a fatal error |
| Red blinking (~1/sec) | MCU went silent after running — crashed or wedged update |
| **Blue, then off** | **MCU firmware never started** — see below |

### Blue then off: the card works but there's no menu, no disks, no USB

The firmware is sitting at a flash address your board never loads from. This is
what the wrong address looks like — and because the write itself succeeded, the
flash output gave you no hint.

Reflash with the `--install` command in [Step 4b](#4b-flash-it). It reads your
board's security state and corrects the address.

If you already flashed with an older `--stage1 --stage2` command from a previous
release and hit this, that's the cause — those instructions were wrong for
unfused boards. `--install` fixes it.

### The board shows up as "Bouffalo CDC DEMO" (one serial port, not two)

You have an **unfused** board whose bootloader is Sipeed's encrypted image,
which its silicon cannot decrypt. It isn't damaged and nothing you did caused
it — that board shipped this way.

Fix it with the `--install` command in [Step 4b](#4b-flash-it), which detects
the unfused state and installs a bootable plaintext image.

### `openFPGALoader` can't find my board

First check whether your board is **unfused** (the `eFuse state:` line from
flashing, or run `python3 mcu/a2n20-mcu-program --detect` in boot mode).

- **Unfused:** this is expected and permanent. The firmware lives at `0x0` and
  replaced the USB-JTAG bridge; the host firmware presents no USB device at all.
  Nothing will bring `openFPGALoader` back short of reflashing a bootloader.
  Update the FPGA from the OSD **FPGA UPDATE** menu with `fpga/*.bin` instead.
- **Fused:** work through the list below.

**On a fused board, in order:**

1. **Did you power the board up while it was already connected?** If the board
   was already running when you plugged your computer in, its own firmware has
   claimed the USB port and will not give it up. **Leave the cable connected and
   power-cycle the board**, then try again. This is the most common cause on a
   card that has been flashed before, and it looks exactly like dead hardware.
2. **Is it a data cable?** Charge-only USB-C cables and adapters make the board
   look electrically absent. Try a different cable — this is the most common
   cause on a brand-new setup.
3. **Is it the Debug port?** The USB-C port on the BL616 side.
4. **Windows:** did the Zadig driver swap succeed on Interface 0?
5. **Linux:** are the udev rules installed and did you log out and back in after
   the `plugdev` group change? Test with `sudo` to confirm it's a permissions
   problem.
6. **Is the MCU in boot mode?** Boot mode replaces the JTAG interface with the
   Bouffalo bootloader. Power-cycle normally, no buttons held.

**Do not run these steps on an unfused board.** Power-cycling will never restore
JTAG there, and you will go in circles. Check the eFuse state first.

### The board was working, then openFPGALoader stopped seeing it

If a bitstream write was interrupted, the FPGA fails to configure at power-up and
holds the flash pins, locking out the programmer. Symptoms: every operation reads
`JEDEC ID: 0xff`, and you get a misleading "block protection is set" message.

**S2-button recovery:**

1. Unplug USB
2. **Press and hold S2**
3. Plug USB-C into the Debug port while still holding S2
4. Release S2
5. Immediately retry the Step 3 flash command

Holding S2 forces JTAG active at power-up, overriding the corrupt bitstream's
pin configuration and freeing the flash bus. After one successful write, the
valid image boots cleanly and you won't need S2 again.

### MCU flash fails or times out

The tool automatically retries at a lower speed. If it still fails, redo the
boot-mode button sequence — the board most likely wasn't in boot mode.

### Gamepad connects then drops

Known open issue with some 8BitDo Bluetooth models. Try a wired XInput
controller.

---

## Reporting problems

This is an experimental release and reports are the point. Please include:

1. **Which files you flashed** — exact filenames from this release
2. **The status LED behavior** at power-on
3. **The complete terminal output** of the flashing command that failed
4. **Your board type** — the `eFuse state: … boot_info=…` line the MCU tool
   prints tells us exactly what hardware you have
5. **Your OS and version**
6. **Which Apple II model**, and what else is in the machine (language card,
   other cards, and which slots)

Open an issue at
[github.com/a2fpga/a2fpga_core/issues](https://github.com/a2fpga/a2fpga_core/issues).
