# Upgrading from the 2024 firmware — quick guide (@RELEASE_DATE@)

**For you if** your A2N20v2 card is still on one of the 2024 releases
(`A2N20V2-FIRMWARE-08-17-2024`, `10-12-2024` or `12-14-2024`), or any core you
flashed with `openFPGALoader` back then. Same card and Tang Nano 20K; nothing
to buy, solder or remove.

You need a computer **once**. After this upgrade, both halves of the card
update themselves from a USB stick through the on-screen menu.

This page is the short version. Every step links to the full procedure in
[INSTRUCTIONS.md](INSTRUCTIONS.md) if you need more detail or something
doesn't match.

---

## The one rule: FPGA first, then MCU

1. **The FPGA core first**, over USB from your computer (`openFPGALoader`)
2. **Then the BL616 MCU firmware** (`a2n20-mcu-program --install`)

Why the order matters:
- Your 2024 core can't run the new on-screen menu, so the first FPGA flash has
  to come from the computer.
- On an **unfused** Tang Nano 20K, installing the MCU firmware removes the USB
  programming (JTAG) bridge for good. That's expected, but do it last.

You don't need to know whether your board is fused or unfused. The tools work it
out, and the steps below say where it matters.

---

## What you need

- A computer running macOS or Linux. Windows commands are in INSTRUCTIONS.md,
  marked **unverified**.
- A USB-C **data** cable to the Tang Nano 20K's **Debug** port. A charge-only
  cable makes the board look completely absent.
- `openFPGALoader`: see [Step 1](INSTRUCTIONS.md#step-1--install-openfpgaloader).
- **Python 3.12 or older** with the Bouffalo flashing library. Python 3.13+ will
  not work, because the library needs `telnetlib`, which 3.13 removed:
  ```bash
  python3.12 -m venv .venv
  ./.venv/bin/pip install bflb-iot-tool
  ```
  Then use `./.venv/bin/python` wherever this guide says `python3`.
- For using the card afterward: a USB hub, an XInput game controller and a
  FAT32 USB stick. See [What you need](INSTRUCTIONS.md#what-you-need).

Unzip this release and run every command below from the unzipped folder.

---

## Step 1 — Check the computer can see the FPGA

**Connect the USB cable first, then power the board.** Hold no buttons. Then:

```bash
openFPGALoader -b tangnano20k --detect
```

- **Shows `idcode 0x81b` / `GW2A(R)-18(C)`:** go to Step 2.
- **Nothing found:** first leave the cable connected and power-cycle the board.
  Then try another cable. On most boards that's the whole fix.
- **Still nothing, or the board appears as one serial port called
  "Bouffalo CDC DEMO":** you probably have an **unfused** board with no JTAG
  bridge installed. Put it in boot mode (see Step 3a), then run:
  ```bash
  cd mcu
  python3 ./a2n20-mcu-program --stage1 --port <PORT> --non-interactive --verify-flash
  ```
  This installs the right bootloader for your board, which brings JTAG back.
  Unplug, then **connect the cable, then power the board**, and repeat the
  `--detect` above.

## Step 2 — Flash the FPGA core

```bash
openFPGALoader -b tangnano20k -f --verify fpga/a2n20v2_enh-FPGA-fb-@RELEASE_DATE@.fs
```

**This takes 3–4 minutes and looks stalled. Do not interrupt it.** An
interrupted write makes the board look bricked
([recoverable](INSTRUCTIONS.md#the-board-was-working-then-openfpgaloader-stopped-seeing-it),
but avoid it). It must finish without errors.

## Step 3 — Flash the MCU firmware

**3a. Boot mode:**
1. Unplug the USB cable
2. Hold the recessed **UPDATE** button behind the HDMI connector
3. Plug the cable back in, then release the button

The board now shows up as one serial port: `/dev/ttyACM0` on Linux,
`/dev/cu.usbmodem…` on macOS.

**3b. Install:**

```bash
cd mcu
python3 ./a2n20-mcu-program --install \
    --firmware a2n20v2_enh-MCU-host-@RELEASE_DATE@.bin \
    --port <PORT> --non-interactive --verify-flash
```

Use `--install`, and always name the `MCU-host` file. **Write down the
`eFuse state:` line it prints.** Success looks like one of these:

| Your board | You'll see | Afterward |
|---|---|---|
| **Fused** (most retail boards) | `verified … at 0x40000` | JTAG still works |
| **Unfused** | `verified … at 0x0` | `openFPGALoader` can no longer see the board, and it shows up as no USB device at all. **That's normal.** Future FPGA updates use the menu. |

## Step 4 — First boot

1. **Disconnect the computer.**
2. Put the card in the Apple II and power on.
3. Plug the hub into the Debug port, with the controller and USB stick on it.

The status LED should turn **green**. Press **SELECT** on the controller for the
menu. Disk images go on the stick: see
[Prepare a USB stick](INSTRUCTIONS.md#optional--prepare-a-usb-stick-with-disk-images).

---

## From now on: no computer

Copy a newer release's `.bin` files to the USB stick and use the menu:

- **FIRMWARE UPDATE:** the `mcu/…-MCU-host-….bin`
- **FPGA UPDATE:** the `fpga/…-FPGA-….bin` (the `.bin`, not the `.fs`)

See [Updating later without a PC](INSTRUCTIONS.md#updating-later-without-a-pc).

## If something isn't right

- **LED blue, then off; no menu:** the MCU firmware is at the wrong address. Re-run
  Step 3 with `--install`. See
  [Blue then off](INSTRUCTIONS.md#blue-then-off-the-card-works-but-theres-no-menu-no-disks-no-usb).
- **Anything else:** see [Troubleshooting](INSTRUCTIONS.md#troubleshooting).
  When you report a problem, include the LED color and your `eFuse state:` line.
- **Want the old setup back?** See [Reverting to stock](INSTRUCTIONS.md#reverting-to-stock).
  Everything here is reversible.

Boards older than hardware revision v3921 aren't supported. Every publicly sold
Tang Nano 20K is v3921 or later.
