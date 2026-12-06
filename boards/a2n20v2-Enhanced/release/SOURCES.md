# Recovery firmware — sources and licensing

The two files in this folder are **not** A2FPGA software. They are third-party
bootloader images for the Tang Nano 20K's BL616 microcontroller, included so you
can restore your board to its original state or repair a board whose bootloader
can't chain-load our firmware.

They are redistributed here unmodified. Byte-for-byte checksums are in the
release's `SHA256SUMS` — verify against the upstream sources below if you want
independent confirmation.

You are never required to use these files from this bundle. Both can be
downloaded directly from their original sources, and the flashing tool will
accept a path to a copy you obtained yourself.

---

## `bl616_fpga_partner_20kNano.bin`

**For:** Fused Tang Nano 20K boards (most retail units)

**Origin:** Sipeed — the factory bootloader shipped on the Tang Nano 20K

**Upstream URL:**
https://api.dl.sipeed.com/TANG/Debugger/onboard/BL616/2025030317/bl616_fpga_partner_20kNano.bin

**Version:** `2025030317` — the first Sipeed release supporting chain-load from
flash address `0x40000`. Earlier factory images lack this and cannot start our
firmware.

**Nature:** AES-128 encrypted at rest. It boots **only** on boards whose eFuse
holds Sipeed's key. An unfused board's boot ROM rejects it.

**Licensing:** © Sipeed. This binary carries no accompanying license text or
explicit redistribution grant that we are aware of. It is included here as an
unmodified copy of a file Sipeed distributes publicly and without access
restriction, for the sole purpose of letting owners of Sipeed hardware restore
that hardware to its factory state.

> **Note:** A future release may remove this file and link to Sipeed's URL
> instead. If you are automating around this bundle, prefer the upstream URL.

**If you would rather not use this copy:** download it from the URL above and
pass the path explicitly:
>
> ```
> a2n20-mcu-program --stage1 /path/to/your/bl616_fpga_partner_20kNano.bin ...
> ```

---

## `friend_20k_bl616.bin`

**For:** Unfused Tang Nano 20K boards

**Origin:** The **FPGA-Companion** project (MiSTle-Dev) — its `friend_20k` BL616
build

**Upstream URL:**
https://github.com/MiSTle-Dev/FPGA-Companion/raw/refs/heads/main/src/bl616/friend_20k/friend_20k_bl616.bin

**Project:** https://github.com/MiSTle-Dev/FPGA-Companion

**Nature:** Plaintext (unencrypted). Boots on unfused boards, which reject
Sipeed's encrypted image. Provides the JTAG/UART bridge and can chain-load a
second-stage firmware — the same role Sipeed's image plays on fused boards.

**Licensing:** FPGA-Companion is published under the **Apache License 2.0**,
which permits redistribution of binary forms with attribution. Attribution is
given here, and the file is unmodified.

---

## Why both files are included

The flashing tool's `--stage1` option reads your board's eFuse state from its
boot ROM and selects the correct image automatically — you don't have to know
which kind of board you own, and the command is the same either way.

That auto-selection only works if both images are present. Shipping just one
would break first-time setup for whichever board type was left out, at the exact
moment a user most needs it to work.

---

## Restoring your board

See "Reverting to stock" in `INSTRUCTIONS.md`. In short: enter boot mode and run
`a2n20-mcu-program --stage1` with no path — it picks the right image for your
hardware.
