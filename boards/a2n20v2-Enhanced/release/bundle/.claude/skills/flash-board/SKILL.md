---
name: flash-board
description: Install or update A2FPGA firmware on an A2N20v2 card (Tang Nano 20K) from this release bundle — FPGA bitstream and/or BL616 MCU firmware. Use when the user asks to flash, install, program, update, upgrade, set up, or revert their board. Also covers restoring factory firmware.
---

# Flash the A2N20v2-Enhanced board

Guided installer for this release bundle. Read
[INSTRUCTIONS.md](../../../INSTRUCTIONS.md) for the full procedure — this skill
is the operational flow, not a replacement for it.

**Read the hard rules in [CLAUDE.md](../../../CLAUDE.md) before running anything.**
The `timeout: 600000` rule in particular is not optional.

## Pick the mode

Ask which the user wants if it isn't obvious from their request:

| Mode | When |
|---|---|
| **Plan** | Default opener. Report board state and what would change. Touches nothing. |
| **Install** | Full guided flash — FPGA then MCU |
| **Update without a PC** | Board already runs this firmware. Updates from the OSD menu off a USB stick. **The only option on unfused boards.** |
| **Verify** | Confirm what's on the board matches this release |
| **Revert** | Restore factory firmware |

Start with **Plan** unless the user clearly wants to go straight to installing.
It's free, it catches problems early, and it gives them a chance to back out.

---

## Mode: Plan

1. **Check tools:**

   ```bash
   openFPGALoader --Version
   python3 --version
   python3 -c "import serial; print('bflb deps OK')"
   ```

   > The MCU tool imports `serial` at startup, so **even `--help` fails** with
   > `ModuleNotFoundError: No module named 'serial'` until the dependencies are
   > installed. That error means "deps missing", not "tool broken" — don't
   > diagnose it as anything else. Install before probing:
   > see [Installing prerequisites](#installing-prerequisites).

2. **Verify bundle integrity** before trusting any file:

   ```bash
   shasum -a 256 -c SHA256SUMS
   ```

   On mismatch: stop. Tell the user to re-download. Do not flash.

3. **Ask about physical setup** — is the board connected, and was it powered on
   *after* connecting? (See the connection-order rule in CLAUDE.md.)

4. **Probe:**

   ```bash
   openFPGALoader -b tangnano20k --detect
   python3 mcu/a2n20-mcu-program --detect
   ```

5. **Report:** what's reachable, what's installed, what this release would
   change, and roughly how long (~3–4 min FPGA, ~1 min MCU, plus physical steps).

---

## Mode: Install

Order is **FPGA first, then MCU**. Two flashes. No intermediate firmware step is
needed to preserve JTAG — if you think it is, re-read the connection-order rule.

### Step 1 — Choose the images

Ask, unless already stated:

- **FPGA core:** `fpga/a2n20v2_enh-FPGA-fb-*.fs` (recommended — the framebuffer
  core this release exists to test) or `fpga/a2n20v2_enh-FPGA-base-*.fs` (baseline
  fallback)
- **MCU firmware:** `mcu/a2n20v2_enh-MCU-host-*.bin` (recommended — standalone USB
  host, menu, disks) or `mcu/a2n20v2_enh-MCU-dev-*.bin` (developer bridge only)

If they don't know, recommend `_fb` + host and explain in one sentence each.

### Step 2 — Confirm connection

Ask the user to:
1. Connect the board's **Debug** port (USB-C on the BL616 side) to this computer
2. **Then** power the board — no buttons held

Wait for confirmation. Then verify:

```bash
openFPGALoader -b tangnano20k --detect
```

Must show `idcode 0x81b` / `GW2A(R)-18(C)`. If not, **do not proceed** — go to
the `diagnose-board` skill.

### Step 3 — Flash the FPGA

```bash
openFPGALoader -b tangnano20k -f --verify fpga/<chosen>.fs
```

**Run with `timeout: 600000`.** Tell the user beforehand that it takes 3–4
minutes and will appear to stall, and that they must not unplug the board.

Check the exit code. On failure, stop and report — do not retry with extra flags.

### Step 4 — Boot mode for the MCU

Ask the user to:
1. **Disconnect** USB from the board
2. **Hold** the **UPDATE** button (recessed, behind the HDMI connector)
3. **Plug in** USB-C to the Debug port while still holding
4. **Release** UPDATE

Wait for confirmation, then find the port:

```bash
ls /dev/cu.usbmodem*     # macOS
ls /dev/ttyACM*          # Linux
```

Windows: ask them to check Device Manager → Ports (COM & LPT).

If no new port appeared, the button sequence didn't take. Ask them to redo it —
**do not** proceed or improvise.

### Step 5 — Flash the MCU

One command, for first installs and updates alike:

```bash
python3 mcu/a2n20-mcu-program --install \
    --firmware mcu/<chosen>.bin \
    --port <PORT> --non-interactive --verify-flash
```

`--install` probes the eFuse state and writes the firmware to the address that
board can boot from — `0x40000` on fused boards, `0x0` on unfused ones. **Do not
substitute `--stage1`/`--stage2` yourself.** An unfused board flashed at
`0x40000` verifies byte-perfect and never runs; that mistake shipped in an
earlier version of this skill and cost a user a full debugging session.

Always pass `--firmware`. Never run the tool bare. See CLAUDE.md rules 3 and 4.

**Require a `flashed successfully` line and a matching read-back line.** The
address varies by board type — match whichever the tool reports:

```
[OK] verified <N> bytes at 0x40000 match the image     # fused
[OK] verified <N> bytes at 0x0 match the image         # unfused
```

`0x0` is correct on an unfused board, not an error.

**Record the `eFuse state:` line** — it determines everything downstream
(whether they keep JTAG, and how they update the FPGA next time), and it is the
single most useful field in a bug report.

If the tool refuses with "this board is UNFUSED", that guard is working as
intended. Follow the command it prints. Do not pass `--force`.

### Step 6 — Hand off to the human

Tell the user:

1. **Disconnect the board from this computer entirely** — the MCU firmware only
   starts when no computer is enumerating it
2. Install the card in the Apple II and power on
3. Plug the USB hub in, with gamepad and USB stick already attached
4. Press **SELECT** on the gamepad for the menu

Then **ask what the status LED is doing.** Green = working. Anything else, go to
`diagnose-board`. This is the only success confirmation that exists — you cannot
verify it yourself.

**If the board was unfused,** also tell them, so it doesn't surprise them later:

- `openFPGALoader` will no longer see this board, and the card presents no USB
  device to a PC at all. Both are expected, not faults.
- Future FPGA updates go through the OSD **FPGA UPDATE** menu using
  `fpga/*.bin` copied to their USB stick — not the `.fs`, and not a PC.
- The UPDATE button still puts it in boot mode, so the MCU can always be
  reflashed.

---

## Mode: Update without a PC

For a board already running this firmware. No JTAG, no boot mode, no flashing
tool — everything happens on the card.

**Use this mode whenever the board is unfused.** Those boards have no USB-JTAG
after install, so `openFPGALoader` will never reach them and Install's Step 3
cannot work. It is not a fault to diagnose.

You cannot run any of this yourself — the user drives the on-screen menu. Your
job is to tell them which file to copy and to read back what they see.

1. **USB stick:** FAT32, **MBR** partition scheme. Not exFAT, not GPT.
2. **Copy the right file — this is the step that goes wrong:**

   | Updating | Copy | Not |
   |---|---|---|
   | FPGA core | `fpga/<chosen>.bin` | the `.fs` |
   | MCU firmware | `mcu/a2n20v2_enh-MCU-host-*.bin` | the device build |

   The OSD validates and cleanly rejects a `.fs`, so a mistake here is
   recoverable — but it looks like a broken release to the user. Name the exact
   file.
3. **Menu → FPGA UPDATE** (or **FIRMWARE UPDATE**) → choose the file
4. It stages and verifies in the background; disks keep working. Wait for
   **READY**, then **INSTALL NOW**
5. **Do not power off while it writes.** Tell them this before they start.
6. Ask what the status LED does after it restarts

If the menu rejects the file, check the format table above before anything else
— it is almost always a `.fs` copied where a `.bin` belongs.

---

## Mode: Verify

```bash
shasum -a 256 -c SHA256SUMS
openFPGALoader -b tangnano20k --detect
python3 mcu/a2n20-mcu-program --detect
```

Then ask for the LED color and whether the menu opens on SELECT. Report what
matches this release and what doesn't.

Note: a running **host** firmware is invisible over USB — `--detect` finding no
serial device is expected, not a failure.

**On an unfused board both `--detect` commands find nothing, and that is a pass.**
The firmware replaced the JTAG bridge and presents no USB device. Do not report
this as a fault. Verify by the status LED and the OSD menu instead:
`shasum -a 256 -c SHA256SUMS` still checks the bundle, and the LED plus a
working SELECT menu is what confirms the board.

---

## Mode: Revert

Restores factory bootloader. Confirm the user wants this first.

Put the board in boot mode (Step 4 above), then:

```bash
python3 mcu/a2n20-mcu-program --stage1 \
    --port <PORT> --non-interactive --verify-flash
```

With no path, `--stage1` reads the board's eFuse state and picks the correct
factory image automatically — signed Sipeed image for fused boards,
`friend_20k` for unfused. See `recovery/SOURCES.md`.

To also replace the FPGA core, flash a different bitstream with the Step 3
command.

---

## Installing prerequisites

Detect the OS first (`uname`). Never guess.

**openFPGALoader**

| OS | Command |
|---|---|
| macOS | `brew install openfpgaloader` |
| Debian/Ubuntu | `sudo apt install openfpgaloader` |
| Arch | `sudo pacman -S openfpgaloader` |
| Fedora | `sudo dnf copr enable mobicarte/openFPGALoader && sudo dnf install openFPGALoader` |

Linux also needs udev rules and a `plugdev` group membership — see
INSTRUCTIONS.md Step 1. **The group change requires a logout/login**; tell the
user rather than trying to work around it.

**Windows is UNVERIFIED in this release.** It needs MSYS2 plus a Zadig driver
swap on Interface 0. Walk the user through INSTRUCTIONS.md Step 1 and be explicit
that it hasn't been confirmed on this hardware. Don't present guesses as fact.

**Python tooling**

```bash
pip install bflb-iot-tool
```

On "externally-managed-environment" errors, use a venv:

```bash
python3 -m venv .venv && ./.venv/bin/pip install bflb-iot-tool
```

then run the tool with `./.venv/bin/python`.

Anything requiring `sudo`: show the command and let the user run it, or ask
before running it yourself.

---

## When something fails

Stop. Report exactly what happened — full command output, exit code. Then switch
to the `diagnose-board` skill.

Do not retry with different flags, different tools, or a "let me try another
approach." On this hardware, improvisation is how boards get bricked.
