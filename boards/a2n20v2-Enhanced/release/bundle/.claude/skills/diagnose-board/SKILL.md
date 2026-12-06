---
name: diagnose-board
description: Troubleshoot an A2N20v2 card that isn't working — board not detected, no video, no menu, no disks, LED wrong color, flashing failed — and produce a complete bug report. Use when the user says their board is broken, bricked, not detected, or behaving unexpectedly.
---

# Diagnose an A2N20v2-Enhanced board

Two jobs: find the fault, and produce a bug report the maintainers can act on.
Do both — even when you fix it, the report is worth having.

**Read the hard rules in [CLAUDE.md](../../../CLAUDE.md) first.** Diagnosis must
not make things worse. Nothing in this skill writes to the board except where a
step explicitly says so and the user has agreed.

---

## Start here: the LED

The status LED is driven by the **FPGA**, not the MCU, so it reports honestly
even when the MCU is dead. It is the fastest and most reliable first
observation — and you cannot see it.

**Ask: "What is the status LED doing right now?"**

| LED | Meaning | Go to |
|---|---|---|
| **Green** | Normal — MCU up, USB device connected | [Green but wrong](#green-but-something-is-still-wrong) |
| Blue steady | Powered; MCU hasn't communicated yet | [Blue / blue-then-off](#blue-or-blue-then-off) |
| **Blue, then off** | **MCU firmware never started** | [Blue / blue-then-off](#blue-or-blue-then-off) |
| Cyan | Firmware booting — wait a few seconds and re-ask | — |
| Yellow | Running, no usable USB device found | [USB devices](#usb-devices-not-detected) |
| Magenta / white | Self-update in progress — **do not interrupt** | Wait |
| Red steady | MCU reported a fatal error | [Collect and report](#build-the-report) |
| Red blinking | MCU crashed or wedged after running | [Collect and report](#build-the-report) |
| **Dark** | No power | [No power](#no-power) |

---

## No power

Board is not powered at all.

1. **Is the USB cable a data cable?** Charge-only USB-C cables and adapters make
   the board look electrically absent, with no diagnostic. This caused a real
   field failure. Try a different cable — ask them to use one known to carry data.
2. Is it plugged into the **Debug** port (USB-C on the BL616 side)?
3. If it's in the Apple II, is the machine powered?
4. Try a direct connection rather than through a hub or dock.

---

## Board not detected by openFPGALoader

```bash
openFPGALoader -b tangnano20k --detect
```

Expected: `idcode 0x81b`, `manufacturer Gowin`, `model GW2A(R)-18(C)`.

**First, is this board even supposed to have JTAG?** If it is **unfused** and
already flashed, the answer is no and none of the steps below apply — jump to
[6](#6-unfused-board--jtag-is-gone-by-design-not-by-fault). Everything here
assumes a **fused** board.

Work through in order:

### 1. Connection order (most common on a previously-flashed fused card)

If the board powered up *before* the computer was connected, its firmware has
claimed the USB port and **will not give it up**. Plugging in afterward does not
undo it.

**Ask the user to leave the cable connected and power-cycle the board.** Then
retry. This resolves most "suddenly not detected" reports.

Do **not** plan a multi-step firmware reflash to recover JTAG. That is the wrong
problem.

### 2. Cable

See [No power](#no-power) — same check.

### 3. Boot mode

If the MCU is in ROM boot mode, JTAG is replaced by the Bouffalo bootloader.
Power-cycle normally with no buttons held.

### 4. Platform setup

- **Linux:** udev rules installed? User in `plugdev` and logged back in? Test
  with `sudo` to confirm it's permissions.
- **Windows:** Zadig WinUSB swap done on **Interface 0**? (Windows is unverified
  in this release — say so.)

### 5. Corrupt bitstream — `JEDEC ID: 0xff`

If output shows `JEDEC ID: 0xff`, `RDSR 0xff`, or a "block protection is set"
message, an interrupted write corrupted the flash and the failed boot loop is
holding the JTAG pins.

**S2-button recovery** — ask the user to:
1. Unplug USB
2. **Hold S2**
3. Plug USB-C into the Debug port while holding
4. Release S2

Then immediately retry the flash **with `timeout: 600000`**. One good write fixes
it permanently.

### 6. Unfused board — JTAG is gone by design, not by fault

On an unfused board the firmware lives at `0x0`, in the same place the
JTAG-providing bootloader (`friend_20k`) would go. They are mutually exclusive:
a working unfused card **cannot** be reached by `openFPGALoader`, ever. This is
the expected end state, not damage.

Confirm with boot mode + `--detect` before doing anything. If `eFuse state:`
reads `UNFUSED` and the card otherwise works (green LED, OSD opens), **there is
nothing to fix** — say so and stop.

If they genuinely need JTAG back to reflash the FPGA, boot mode, then:

```bash
python3 mcu/a2n20-mcu-program --stage1 --port <PORT> --non-interactive --verify-flash
```

**Explain the trade first:** this restores JTAG by replacing the firmware, so
the card stops working as a card until they re-run `--install` — which removes
JTAG again. It is a temporary state, not a repair.

Usually they don't need it. The OSD **FPGA UPDATE** menu updates the FPGA from a
USB stick using `fpga/*.bin`, with no PC and no JTAG. Offer that first.

---

## Blue, or blue then off

The FPGA is configured and running, but the MCU firmware never started. The
firmware is at an address nothing loads from. A flash to the wrong address
**verifies perfectly and still never runs**, so a clean flash log proves nothing
here.

**Find out which board it is before touching anything.** Put it in boot mode
(unplug USB, hold UPDATE, plug USB-C into the Debug port, release) and run:

```bash
python3 mcu/a2n20-mcu-program --detect
```

Read the `eFuse state:` line. It decides the fix, and it belongs in any report:

- **`UNFUSED`** — the firmware must go at `0x0`. Nothing that boots on unfused
  silicon can chain-load `0x40000`, so a Stage-2 install can never work on this
  board, no matter how many times it is reflashed.
- **`FUSED`** — the factory Stage 1 predates chain-load support. Reflashing
  Stage 1 upgrades it.

Both are fixed by the same command, which picks the right layout itself:

```bash
python3 mcu/a2n20-mcu-program --install \
    --firmware mcu/a2n20v2_enh-MCU-host-*.bin \
    --port <PORT> --non-interactive --verify-flash
```

**Do not reflash "both stages" to fix this.** That was the advice in an earlier
version of this skill and it is wrong on unfused boards — it reinstalls exactly
the layout that cannot boot, and the verify output looks perfect every time.

Other possibility: the **device/bridge** firmware was flashed instead of the host
build (bare `--stage2` defaults to it). Symptom is a garbage screen and no menu.
Same fix, with the host `.bin`.

---

## "Bouffalo CDC DEMO" — one serial port instead of two

An **unfused** board carrying Sipeed's encrypted bootloader, which its silicon
can't decrypt. Not damage, not user error — it shipped that way.

Fix with the `--install` command above. It reads the eFuse state, sees `UNFUSED`,
and writes the firmware to `0x0` — replacing the encrypted bootloader the chip
can't run with one it can.

---

## USB devices not detected

Yellow LED, or gamepad/stick not seen:

1. **Plug order:** devices already attached when the board powers up are detected
   reliably; hot-plugging into a hub with other live devices is sometimes missed.
   Power-cycle with everything already plugged in.
2. **Gamepad type:** must be XInput. Some 8BitDo Bluetooth models connect then
   drop — known open issue. Try a wired controller.
3. **USB stick:** must be FAT32 with an **MBR** partition scheme. Not exFAT, not
   GPT.

---

## Green but something is still wrong

MCU is healthy, so the fault is elsewhere. Narrow it down:

- **No video / wrong video** — which core is flashed? Have them try the other
  (`_fb` ↔ baseline); if the fault follows one core, that's a strong signal and
  exactly what this release wants reported.
- **No disks** — USB stick format (FAT32/MBR)? Do images appear in the menu?
- **No menu on SELECT** — likely the device/bridge firmware; check with
  `mcu/a2n20-mcu-program --detect`.
- **Networking** — supported adapters are RTL8152 and AX88772x only.

**Ask which Apple II model and what else is installed.** Machine-specific faults
are real here, and a fault seen on one machine has been traced to that specific
motherboard before. If they have another Apple II, testing there is one of the
highest-value things they can do — and if it works there, say so plainly rather
than hunting further in the firmware.

---

## Build the report

Always produce this, even if you fixed the problem. Collect:

```bash
# Bundle integrity
shasum -a 256 -c SHA256SUMS

# FPGA reachable?
openFPGALoader -b tangnano20k --detect

# What firmware is running?  (needs deps — see note below)
python3 mcu/a2n20-mcu-program --detect

# Tool versions + OS
openFPGALoader --Version
python3 --version
uname -a
```

> If `a2n20-mcu-program` fails with `ModuleNotFoundError: No module named
> 'serial'`, its Python dependencies aren't installed — `pip install
> bflb-iot-tool`. That is not a board fault and not a corrupt bundle. It happens
> on `--help` too, since the import runs at startup.

Then write up:

```markdown
## Environment
- Release: a2n20v2-enhanced-EXPERIMENTAL-@RELEASE_DATE@
- OS + version:
- openFPGALoader version:
- Apple II model:
- Other cards installed (and slots):

## Files flashed
- FPGA core:
- MCU firmware:

## Board identity
- eFuse state line from a2n20-mcu-program:
- openFPGALoader --detect output:

## Symptom
- Status LED behavior at power-on:
- What the Apple II screen shows:
- What was expected instead:

## Command output
<full output of the failing command, including exit code>

## Steps already tried
```

The **LED behavior** and the **`eFuse state:` line** are the two most diagnostic
fields and the two users never think to include. Make sure both are filled in.

If you couldn't get the eFuse line (board never entered boot mode), say so
explicitly rather than leaving it blank.

File at: https://github.com/a2fpga/a2fpga_core/issues

---

## Do not

- Retry a failed flash repeatedly, or with added flags
- Reach for another flashing tool
- Write to MCU address `0x0` with anything but `a2n20-mcu-program` (`--install`,
  or `--stage1` to restore the factory bootloader). Writing `0x0` is **normal**
  on unfused boards — don't treat it as a red flag
- Tell the user a board is bricked. **No board here is permanently brickable** —
  the ROM bootloader is in mask ROM and the UPDATE-button path always works.
