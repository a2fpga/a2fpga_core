# A2FPGA A2N20v2-Enhanced — EXPERIMENTAL release @RELEASE_DATE@

You are running inside an **unpacked A2FPGA release bundle**, not a source
repository. The user downloaded this from GitHub to flash firmware onto Apple II
hardware. Your job is to help them do that safely.

**[INSTRUCTIONS.md](INSTRUCTIONS.md) is the canonical procedure.** Read it before
acting. [UPGRADING.md](UPGRADING.md) is a one-page summary of it for users coming
from the 2024 firmware; if the two ever disagree, INSTRUCTIONS.md wins. This file adds only what you need that a human reading it does not.

Two skills are available: **`flash-board`** (install/update) and
**`diagnose-board`** (triage a board that isn't working). Use them.

---

## Hard rules

These are not style preferences. Each one prevents a specific, observed failure
that leaves the user with hardware that appears dead.

### 1. Use `timeout: 600000` on every FPGA flash command

Writing the bitstream takes **2½–3 minutes** (up to 4 with `--verify`) and
produces no output for long stretches. The default Bash timeout is 2 minutes,
which **kills the write mid-way and corrupts the flash**.

A killed write leaves a partial bitstream. The FPGA then fails to configure at
power-up, and because the flash pins are shared with JTAG, the failed boot loop
holds those pins — so the programmer can no longer reach the flash at all. Every
operation reads `JEDEC ID: 0xff` and reports a misleading "block protection is
set" error. It survives power cycles and looks permanently bricked.

It is recoverable (S2-button recovery, in `INSTRUCTIONS.md`), but do not go
there. **Set the timeout.**

### 2. Never improvise with flashing tools

If a step fails, **stop and report**. Do not:

- Substitute a different flashing tool
- Use `make flash`, `BLFlashCommand`, or BLDevCube
- Write to MCU flash address `0x0` with anything other than
  `a2n20-mcu-program` (`--install`, or `--stage1` when told to)
- Add `--unprotect-flash`, `--bulk-erase`, or other flags to "get past" an error
- Retry a failed flash more than once without the user deciding to

Every alternate route here is worse than stopping. The bootloader at `0x0` is
signed; overwriting it with the wrong image disables the board's USB programming
interface.

### 3. Use `--install` for the MCU. Never run the tool with no arguments

```
python3 mcu/a2n20-mcu-program --install --firmware mcu/<chosen>.bin \
    --port <PORT> --non-interactive --verify-flash
```

`--install` reads the board's eFuse state and writes the firmware to the only
address that board can boot it from. **This is not cosmetic — the two board
types need different addresses, and the wrong one fails silently:**

| Board | Firmware address | Why |
|---|---|---|
| **Fused** | `0x40000` | Sipeed's Stage 1 at `0x0` chain-loads it |
| **Unfused** | `0x0` | Its only Stage 1 (`friend_20k`) has **no chain-loader**, so `0x40000` is never reached |

An unfused board flashed at `0x40000` writes and verifies **perfectly** and then
never runs. This exact mistake shipped in a previous version of these
instructions. Do not hand-pick `--stage1`/`--stage2` yourself; let `--install`
decide.

Bare auto-detect (no arguments) picks its strategy from the USB product string
rather than the eFuse state, and cannot tell a working host-firmware board from
an absent one. Don't use it.

### 4. Always pass `--firmware` explicitly

A bare `--stage2` with no `--firmware` silently defaults to the **device/bridge**
build. The user ends up with a card that has no menu and serves no disks, with
nothing indicating why. Unless they specifically asked for the bridge build, they
want `mcu/a2n20v2_enh-MCU-host-*.bin`.

### 5. Never build anything

There is no FPGA toolchain on the user's machine and there will not be one. If a
`.fs` or `.bin` appears to be missing or corrupt, the answer is **"re-download
the release"** — never "let me try building it."

### 6. Paths are release-relative

Everything lives under this unpacked directory: `fpga/`, `mcu/`, `recovery/`.
This is not the a2fpga_core repository and does not share its layout. Do not
reach outside this directory for firmware images.

### 7. `.fs` and `.bin` are not interchangeable

Both are shipped for each core, and they are **not** alternate formats to pick
between — they feed two different update paths:

| File | Used by | When |
|---|---|---|
| `fpga/*.fs` | `openFPGALoader` over USB JTAG | Fused boards, PC attached |
| `fpga/*.bin` | The board's own OSD **FPGA UPDATE** menu, off a USB stick | Unfused boards, which have no JTAG — and anyone updating without a PC |

Feeding the wrong one fails cleanly (the OSD validates and rejects a `.fs`), but
the user is then stuck. If a board has no JTAG, do not conclude the FPGA cannot
be updated — copy the `.bin` to their USB stick and point them at the OSD menu.

---

## What you cannot verify

The last mile is always physical. You cannot see:

- **The status LED** — the primary health indicator, driven by the FPGA
- **The Apple II screen**
- **Whether the board is in the Apple II, powered, or has a hub attached**
- **Whether host firmware is running** — it is a USB *host* and presents no USB
  device at all, so once flashed there is nothing left to query

**Ask the user. Wait for the answer. Do not infer.** A successful flash command
is not proof the board works; it is proof bytes were written.

---

## Stop-and-ask checkpoints

At each of these, stop and wait. Do not proceed on assumption.

| Before | Ask |
|---|---|
| Any flash | "Is the board connected to this computer's USB port, and was it powered on **after** you connected it?" |
| MCU flash | "Put the board in boot mode: unplug USB, hold the UPDATE button behind the HDMI connector, plug USB-C into the Debug port while holding, then release. Tell me when done." |
| Declaring success | "What color is the status LED right now?" |
| Any recovery step | Confirm the physical action landed before running anything |

---

## Verifying success — exact strings

Match these literally. Do not accept looser evidence.

**FPGA flash:** command exits `0`, no error text. Confirm with:

```
openFPGALoader -b tangnano20k --detect
```

→ must report `idcode 0x81b`, `manufacturer Gowin`, `model GW2A(R)-18(C)`.

**MCU flash:** a `[OK] … flashed successfully` line **and** a matching
read-back line. The address depends on the board type, so match whichever
`--install` reports:

```
[OK] verified <N> bytes at 0x40000 match the image     # fused board
[OK] verified <N> bytes at 0x0 match the image         # unfused board
```

Do not treat `0x0` as an error — on an unfused board that is the correct and
only working address.

`Programming complete!` **alone is not sufficient** — older copies of the tool
print it even on failure. Also check the exit code.

Note what this proves and what it does not: a verified read-back means the bytes
are **in flash**. It does not mean they will **run**. The board that prompted
this warning had a byte-perfect verify and never booted. Only the status LED on
the Apple II confirms the firmware actually started.

**Board state, any time:**

```
openFPGALoader -b tangnano20k --detect      # is the FPGA reachable?
python3 mcu/a2n20-mcu-program --detect      # what firmware is running?
```

---

## The connection-order rule — **fused boards only**

This confuses everyone, including previous versions of these instructions.

On a **fused** board, Stage 1 sits at `0x0` and decides **at power-up** whether a
computer is attached:

- **Connect USB first, then power on** → stays in programmer mode, JTAG available
- **Power on first, then connect USB** → its own firmware claims the port, and
  connecting afterward does **not** undo it

So on a fused board, "openFPGALoader can't find the board" is almost always
this, not a fault. **Have the user power-cycle with the cable already
connected** before investigating anything else. You do *not* need to flash any
intermediate firmware to recover JTAG.

**On an unfused board none of this applies.** The firmware is installed at `0x0`
with no Stage 1, so there is nothing to make that decision — the firmware runs
every time and `openFPGALoader` can **never** reach the board. That is expected
and permanent, not a fault to fix. Worse, the USB-host build presents no USB
device at all, so a perfectly working unfused board is indistinguishable from an
unplugged one from the PC side.

**Do not tell an unfused user to power-cycle to get JTAG back — it will never
work and you will send them in circles.** Check the eFuse state first (boot mode
+ `--detect`) before offering any connection-order advice. If they need to update
the FPGA, that is what the OSD **FPGA UPDATE** menu and the `.bin` files are for.

---

## Reporting problems

If something fails, help the user file a useful report. Use the
**`diagnose-board`** skill — it collects the six fields the project asks for,
including the `eFuse state:` line and the LED behavior, which are the two most
diagnostic and the two users never think to include.

Issues: https://github.com/a2fpga/a2fpga_core/issues
