#!/usr/bin/env python3
"""Run the SmartPort HDD ROM (hdl/disk/hdd_sp_rom.hex) on an emulated 6502
against a model of the card's registers. Requires py65 (pip install py65).

Checks the three entries of the slot page: boot, the ProDOS block driver and
the SmartPort dispatcher, including blocks past 65535. The card model answers
EXECUTE at once (no busy) and steps the sector buffer once per access; the
bus-level behaviour of hdd.sv is the Verilator bench's job (run.sh).
"""
import os
import sys

from py65.devices.mpu6502 import MPU
from py65.memory import ObservableMemory

HERE = os.path.dirname(os.path.abspath(__file__))
ROM_HEX = os.path.join(HERE, "..", "..", "hdl", "disk", "hdd_sp_rom.hex")

SLOT = 6
N0 = SLOT << 4
IO = 0xC080 + N0
SENTINEL = 0x02F0          # callers return here


def block_data(unit, lba):
    return bytes(((lba * 7 + i * 3 + unit * 101 + (lba >> 8) + (lba >> 16)) & 0xFF)
                 for i in range(512))


class Card:
    def __init__(self, four=False):
        # unit 0: 346070 blocks (the 177 MB volume), writable; the rest per test
        self.four = four                       # hdd.sv UNITS = 4
        self.size = [346070, 0, 0, 0]
        self.online = [True, False, False, False]
        self.readonly = [False, False, False, False]
        self.written = {}
        self.cmd = self.unit = self.blk_l = self.blk_h = self.blk_x = 0
        self.ptr = 0
        self.buf = bytearray(512)
        self.err = 0
        self.result = 0
        self.last_exec = None

    def u(self):
        return (self.unit >> 7) | (((self.unit & 1) << 1) if self.four else 0)

    def read(self, addr):
        r = addr - IO
        u = self.u()
        if r == 0:
            self.execute()
            return 0
        if r == 1:
            return (0x40 if self.readonly[u] else 0) | \
                   (0x20 if self.online[u] else 0) | \
                   (0x02 if self.four else 0) | self.err
        if r == 2:
            return self.cmd
        if r == 3:
            return self.unit
        if r == 6:
            return self.blk_l
        if r == 7:
            return self.blk_h
        if r == 8:
            v = self.buf[self.ptr]
            self.ptr = (self.ptr + 1) & 511
            return v
        sat = min(self.size[u], 0xFFFF)
        if r == 9:
            return sat & 0xFF
        if r == 0xA:
            return sat >> 8
        if r == 0xB:
            return self.result
        if r == 0xC:
            return self.blk_x
        if r in (0xD, 0xE, 0xF):
            return (self.size[u] >> (8 * (r - 0xD))) & 0xFF
        return 0xFF

    def write(self, addr, value):
        r = addr - IO
        if r == 2:
            self.cmd = value
            self.ptr = 0
        elif r == 3:
            self.unit = value
        elif r == 6:
            self.blk_l = value
        elif r == 7:
            self.blk_h = value
        elif r == 8:
            self.buf[self.ptr] = value
            self.ptr = (self.ptr + 1) & 511
        elif r == 0xC:
            self.blk_x = value

    def execute(self):
        u = self.u()
        lba = self.blk_l | (self.blk_h << 8) | (self.blk_x << 16)
        self.last_exec = (self.cmd, u, lba)
        self.ptr = 0
        self.err, self.result = 0, 0
        if not self.online[u]:
            self.err, self.result = 1, 0x28
        elif self.cmd == 1:
            if lba >= self.size[u]:
                self.err, self.result = 1, 0x27
            else:
                self.buf[:] = self.written.get((u, lba), block_data(u, lba))
        elif self.cmd == 2:
            if self.readonly[u]:
                self.err, self.result = 1, 0x2B
            else:
                self.written[(u, lba)] = bytes(self.buf)
        elif self.cmd not in (0, 3):
            self.err, self.result = 1, 0x27


class Machine:
    def __init__(self, four=False):
        rom = bytes(int(b, 16) for b in open(ROM_HEX).read().split())
        assert len(rom) == 2048, len(rom)
        self.rom = rom
        self.card = Card(four)
        self.mem = ObservableMemory()
        self.mem.subscribe_to_read(range(IO, IO + 16), self.card.read)
        self.mem.subscribe_to_write(range(IO, IO + 16), self.card.write)
        self.mpu = MPU(memory=self.mem)
        for i in range(2048):
            self.mem._subject[0xC800 + i] = rom[i]
        for i in range(256):
            self.mem._subject[0xC000 + (SLOT << 8) + i] = rom[0x700 + i]
        self.mem._subject[0xC061] = 0x00       # button 0 up
        self.mem._subject[SENTINEL] = 0xEA

    def poke(self, addr, data):
        for i, b in enumerate(data):
            self.mem._subject[addr + i] = b

    def peek(self, addr, n):
        return bytes(self.mem._subject[addr + i] for i in range(n))

    def run(self, pc, stop, limit=2_000_000):
        self.mpu.pc = pc
        for _ in range(limit):
            if self.mpu.pc in stop:
                return self.mpu.pc
            self.mpu.step()
        raise RuntimeError("did not stop; pc=%04X" % self.mpu.pc)

    def call(self, target, inline=b""):
        """JSR target from $0300 with inline bytes after it; return state."""
        code = bytes([0x20, target & 0xFF, target >> 8]) + inline + \
            bytes([0x4C, SENTINEL & 0xFF, SENTINEL >> 8])
        self.poke(0x0300, code)
        self.mpu.sp = 0xF0
        self.mpu.p = 0x30                       # interrupts enabled
        self.run(0x0300, {SENTINEL})
        m = self.mpu
        return dict(a=m.a, x=m.x, y=m.y, c=m.p & 1, i=(m.p >> 2) & 1, sp=m.sp)


fails = 0


def check(name, cond, detail=""):
    global fails
    if not cond:
        fails += 1
    print("%-4s %s%s" % ("ok" if cond else "FAIL", name,
                         "" if cond else "  " + str(detail)))


def prodos(m, cmd, unit, buf, block):
    m.poke(0x42, bytes([cmd, unit, buf & 0xFF, buf >> 8, block & 0xFF, block >> 8]))
    return m.call(0xC000 + (SLOT << 8) + 0x0A)


ZP_PATTERN = bytes([0xA1, 0xB2, 0xC3, 0xD4, 0xE5, 0xF6])


def smartport(m, cmd, params, ptr_bytes=2):
    m.poke(0x42, ZP_PATTERN)
    m.poke(0x0400, params)
    inline = bytes([cmd, 0x00, 0x04]) + bytes(ptr_bytes - 2)
    r = m.call(0xC000 + (SLOT << 8) + 0x0D, inline)
    r["zp"] = m.peek(0x42, 6)
    return r


def four_units():
    """The card with four units (hdd.sv UNITS = 4): SmartPort units 3 and 4."""
    m = Machine(four=True)
    c = m.card
    c.size[2], c.online[2] = 70000, True
    c.size[3], c.online[3], c.readonly[3] = 1600, True, True
    r = smartport(m, 0, bytes([3, 0, 0x00, 0x30, 0]))
    check("4 units: SP STATUS unit 0 reports 4 devices",
          (r["a"], r["c"], r["x"]) == (0, 0, 8) and m.peek(0x3000, 1)[0] == 4,
          (r, m.peek(0x3000, 8).hex()))
    r = smartport(m, 0, bytes([3, 3, 0x00, 0x30, 0]))
    check("4 units: SP STATUS unit 3: on line, 70000 blocks",
          m.peek(0x3000, 4) == bytes([0xF8]) + (70000).to_bytes(3, "little"),
          (r, m.peek(0x3000, 4).hex()))
    r = smartport(m, 0, bytes([3, 4, 0x00, 0x30, 0]))
    check("4 units: SP STATUS unit 4: write-protected, 1600 blocks",
          m.peek(0x3000, 4) == bytes([0xB4]) + (1600).to_bytes(3, "little"),
          (r, m.peek(0x3000, 4).hex()))
    blk = 0x010203
    r = smartport(m, 1, bytes([3, 3, 0x00, 0x20]) + blk.to_bytes(3, "little"))
    check("4 units: SP READBLOCK unit 3 block $010203",
          (r["a"], r["c"]) == (0, 0) and c.last_exec == (1, 2, blk) and
          m.peek(0x2000, 512) == block_data(2, blk), (r, c.last_exec))
    data = bytes((i * 11 + 3) & 0xFF for i in range(512))
    m.poke(0x2200, data)
    r = smartport(m, 2, bytes([3, 3, 0x00, 0x22, 9, 0, 0]))
    check("4 units: SP WRITEBLOCK unit 3 block 9",
          (r["a"], r["c"]) == (0, 0) and c.written.get((2, 9)) == data, r)
    r = smartport(m, 1, bytes([3, 4, 0x00, 0x20, 5, 0, 0]))
    check("4 units: SP READBLOCK unit 4 block 5",
          (r["a"], r["c"]) == (0, 0) and c.last_exec == (1, 3, 5) and
          m.peek(0x2000, 512) == block_data(3, 5), (r, c.last_exec))
    r = smartport(m, 1, bytes([3, 5, 0x00, 0x20, 0, 0, 0]))
    check("4 units: SP READBLOCK unit 5: $11, C=1", (r["a"], r["c"]) == (0x11, 1), r)
    r = smartport(m, 1, bytes([3, 1, 0x00, 0x20, 7, 0, 0]))
    check("4 units: SP READBLOCK unit 1 still unit 1",
          c.last_exec == (1, 0, 7) and m.peek(0x2000, 512) == block_data(0, 7),
          c.last_exec)
    # a ProDOS unit byte with stray low bits must not reach units 3 and 4
    r = prodos(m, 1, 0x61, 0x2000, 3)
    check("4 units: ProDOS READ with unit byte $61 stays on unit 1, $43 intact",
          c.last_exec == (1, 0, 3) and m.peek(0x43, 1)[0] == 0x61,
          (c.last_exec, m.peek(0x43, 1).hex()))
    r = prodos(m, 1, 0xE0, 0x2000, 3)
    check("4 units: ProDOS READ drive 2 (no image): $28, C=1",
          (r["a"], r["c"]) == (0x28, 1) and c.last_exec[1] == 1, (r, c.last_exec))


def main():
    m = Machine()
    rom = m.rom
    check("signature $Cn01/03/05/07 = 20 00 03 00",
          (rom[0x701], rom[0x703], rom[0x705], rom[0x707]) == (0x20, 0x00, 0x03, 0x00))
    check("trailer $CnFB..FF = 00 00 00 D7 0A", rom[0x7FB:] == bytes([0, 0, 0, 0xD7, 0x0A]))

    # ---- ProDOS block driver ----
    m.card.blk_x = 0x55                         # stale high byte must not leak
    r = prodos(m, 0, 0x60, 0, 0)
    check("ProDOS STATUS: ok, size saturated to $FFFF",
          (r["a"], r["c"], r["x"], r["y"]) == (0, 0, 0xFF, 0xFF), r)
    r = prodos(m, 1, 0x60, 0x2000, 0x1234)
    check("ProDOS READ block $1234", r["a"] == 0 and r["c"] == 0 and
          m.card.last_exec == (1, 0, 0x1234) and
          m.peek(0x2000, 512) == block_data(0, 0x1234), (r, m.card.last_exec))
    data = bytes((i * 5 + 1) & 0xFF for i in range(512))
    m.poke(0x2200, data)
    r = prodos(m, 2, 0x60, 0x2200, 0x0042)
    check("ProDOS WRITE block $0042", r["a"] == 0 and r["c"] == 0 and
          m.card.written.get((0, 0x42)) == data, r)
    r = prodos(m, 1, 0xE0, 0x2000, 0)
    check("ProDOS READ unit 2 (no image): $28, C=1",
          (r["a"], r["c"]) == (0x28, 1), r)
    check("ProDOS call: stack and interrupt state restored",
          r["sp"] == 0xF0 and r["i"] == 0, r)

    # ---- SmartPort ----
    r = smartport(m, 0, bytes([3, 0, 0x00, 0x30, 0]))
    check("SP STATUS unit 0: 2 devices, 8 bytes",
          (r["a"], r["c"], r["x"], r["y"]) == (0, 0, 8, 0) and
          m.peek(0x3000, 2) == bytes([2, 0x40]), (r, m.peek(0x3000, 8)))
    check("SP call: $42-$47, stack, interrupt state preserved",
          r["zp"] == ZP_PATTERN and r["sp"] == 0xF0 and r["i"] == 0, r)

    r = smartport(m, 0, bytes([3, 1, 0x00, 0x30, 0]))
    check("SP STATUS unit 1: on line, 346070 blocks",
          (r["a"], r["c"], r["x"]) == (0, 0, 4) and
          m.peek(0x3000, 4) == bytes([0xF8]) + (346070).to_bytes(3, "little"),
          (r, m.peek(0x3000, 4).hex()))

    r = smartport(m, 0, bytes([3, 1, 0x00, 0x30, 3]))
    dib = m.peek(0x3000, 25)
    check("SP STATUS unit 1 DIB: 25 bytes, name, type",
          (r["a"], r["c"], r["x"]) == (0, 0, 25) and dib[0] == 0xF8 and
          dib[1:4] == (346070).to_bytes(3, "little") and dib[4] == 9 and
          dib[5:21] == b"A2FPGA HD       " and dib[21:23] == bytes([0x02, 0x20]),
          (r, dib))

    r = smartport(m, 0, bytes([3, 2, 0x00, 0x30, 0]))
    check("SP STATUS unit 2 (no image): off line, 0 blocks",
          (r["a"], r["c"], r["x"]) == (0, 0, 4) and
          m.peek(0x3000, 4) == bytes([0xE8, 0, 0, 0]), (r, m.peek(0x3000, 4).hex()))

    m.card.size[1], m.card.online[1], m.card.readonly[1] = 1600, True, True
    r = smartport(m, 0, bytes([3, 2, 0x00, 0x30, 0]))
    check("SP STATUS unit 2 write-protected",
          m.peek(0x3000, 4) == bytes([0xB4]) + (1600).to_bytes(3, "little"),
          m.peek(0x3000, 4).hex())
    r = smartport(m, 2, bytes([3, 2, 0x00, 0x22, 5, 0, 0]))
    check("SP WRITEBLOCK to a write-protected unit: $2B, C=1",
          (r["a"], r["c"]) == (0x2B, 1), r)

    big = 0x054321                              # past 65535, inside 346070
    r = smartport(m, 1, bytes([3, 1, 0x00, 0x20]) + big.to_bytes(3, "little"))
    check("SP READBLOCK block $054321 (past 32 MB)",
          (r["a"], r["c"], r["x"], r["y"]) == (0, 0, 0, 2) and
          m.card.last_exec == (1, 0, big) and
          m.peek(0x2000, 512) == block_data(0, big), (r, m.card.last_exec))
    check("SP READBLOCK: $42-$47 preserved", r["zp"] == ZP_PATTERN, r["zp"].hex())

    m.poke(0x2200, data)
    r = smartport(m, 2, bytes([3, 1, 0x00, 0x22]) + big.to_bytes(3, "little"))
    check("SP WRITEBLOCK block $054321",
          (r["a"], r["c"]) == (0, 0) and m.card.written.get((0, big)) == data, r)

    r = smartport(m, 1, bytes([3, 3, 0x00, 0x20, 0, 0, 0]))
    check("SP READBLOCK unit 3: $11, C=1", (r["a"], r["c"]) == (0x11, 1), r)
    r = smartport(m, 5, bytes([1, 0]))
    check("SP INIT: ok", (r["a"], r["c"]) == (0, 0), r)
    r = smartport(m, 3, bytes([1, 1]))
    check("SP FORMAT unit 1: ok", (r["a"], r["c"]) == (0, 0), r)
    r = smartport(m, 4, bytes([3, 1, 0x00, 0x30, 0]))
    check("SP CONTROL: $21, C=1", (r["a"], r["c"]) == (0x21, 1), r)
    r = smartport(m, 8, bytes([4, 1, 0, 0, 0, 0]))
    check("SP READ (character): $01, C=1", (r["a"], r["c"]) == (0x01, 1), r)
    r = smartport(m, 0x41, bytes([3, 1, 0, 0x20, 0, 0, 0, 0, 0, 0]), ptr_bytes=4)
    check("SP extended READBLOCK: $01, returns past the 4-byte pointer",
          (r["a"], r["c"]) == (0x01, 1) and r["sp"] == 0xF0, r)

    # a ProDOS call after a SmartPort one must not inherit the high byte
    r = prodos(m, 1, 0x60, 0x2000, 0x0007)
    check("ProDOS READ after SmartPort: block bits 23:16 cleared",
          m.card.last_exec == (1, 0, 7), m.card.last_exec)

    # ---- boot ----
    m.card.blk_x = 0x33
    m.mpu.sp = 0xF0
    pc = m.run(0xC000 + (SLOT << 8), {0x0801, 0xC500})
    check("boot: block 0 at $0800, JMP $0801, X = slot<<4",
          pc == 0x0801 and m.mpu.x == N0 and
          m.peek(0x0800, 512) == block_data(0, 0) and
          m.card.last_exec == (1, 0, 0), ("%04X" % pc, m.mpu.x, m.card.last_exec))
    m.card.online[0] = False
    pc = m.run(0xC000 + (SLOT << 8), {0x0801, 0xC500})
    check("boot with no image: falls to the floppy slot", pc == 0xC500, "%04X" % pc)

    four_units()

    print("HDD SP ROM RESULT: %s" % ("PASS" if not fails else "FAIL (%d)" % fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
