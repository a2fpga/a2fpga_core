# Disk card benches

> Status (2026-12-16): `tb_hdd_late_ack.sv` added (acknowledges that come after the card gave up).
> 2026-12-13: `tb_hdd_smartport.sv` and `test_hdd_sp_rom.py` now also cover the four-unit card (`UNITS = 4`: SmartPort units 3
> and 4, the second unit-select bit, a unit 3 request on unit 1's window). 2026-12-12: `tb_hdd_smartport.sv` and `test_hdd_sp_rom.py` added with the SmartPort
> build of the card (volumes past 32 MB, a2mega). 2026-11-13: `tb_hdd_block.sv` added with the
> hdd.sv write-drain fix.

- `run.sh` — `tb_hdd_block.sv`: the ProDOS HDD card (`hdl/disk/hdd.sv`) moving one 512-byte
  block each way between the 6502 sector buffer and its memory window, driven the way the
  driver ROM does it. Requires Verilator. Written for the one-word write shift root-caused in
  boards/a2p25/docs/HDD_BLOCK_WRITE_SHIFT.md;
  the pre-fix card fails it with every word stored at k+1.
- `run.sh` also runs `tb_hdd_smartport.sv`: `hdd.sv` with `SMARTPORT = 1`. The 2 KB firmware
  image read back through the slot page and the expansion ROM space (taken by a `$Cnxx`
  access, given up at `$CFFF`), the `$Cn07` signature switch, the unit flags and 24-bit size
  registers, and a block number past 65535 reaching `drive_volume_if`.
- `run.sh` also runs `tb_hdd_late_ack.sv`: the card times out on one request (or the Apple is
  reset), another goes up, and the acknowledge for the first arrives. With numbered requests
  (`hdd_ack_gate`) the second stays pending until its own acknowledge; without, it completes
  with the wrong block, which the bench also shows.
- `test_hdd_sp_rom.py` (python3 with `py65`): the SmartPort firmware
  (`hdl/disk/hdd_sp_rom.hex`) on an emulated 6502 against a model of the card's registers:
  boot, the ProDOS driver, and SmartPort STATUS / READBLOCK / WRITEBLOCK including blocks past
  32 MB, with the caller's zero page, stack and interrupt state checked after every call.
