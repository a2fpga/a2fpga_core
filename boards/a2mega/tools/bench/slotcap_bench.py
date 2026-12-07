# Slot-capture bench on the card (2026-11-29): drives the IIgs Monitor with `gs type`, reads the
# card's slot-capture counters (`slotcap`, window 58) and the accelerator's posted-write count
# before and after each exercise, and dumps the fill region out of the HyperRAM shadow.
#   slotcap_bench.py <host> fill        the 2026-11-29 posted-write loop at 01/2000-9FFF, 0xAAAA
#   slotcap_bench.py <host> mix         posted writes interleaved with E1 reads and I/O reads
#   slotcap_bench.py <host> counters    print SEL/E1/PUSH/NOSEL/LATE/POSTED now (before/after a
#                                       benchmark-to-launcher transition done by hand)
# The Monitor must be up (CALL -151 done) with C035:16 and C029:C1 set; the script types them.
import sys, re, time, subprocess, os
sys.path.insert(0, os.path.dirname(__file__))
from console import Console
host, what = sys.argv[1], sys.argv[2]
c = Console(host)
def cap():
    t = c.cmd("slotcap", 2.0)
    m = re.search(r"SEL (\d+) E1 (\d+) PUSH (\d+) NOSEL (\d+) LATE (\d+) \| POSTED (\d+)", t)
    return dict(zip(("sel","e1","push","nosel","late","posted"), map(int, m.groups()))) if m else t
def typ(s, wait=2.0): return c.cmd("gs type " + s + "\\r", wait)
if what == "counters":
    print(cap()); c.close(); sys.exit()
before = cap(); print("before:", before)
typ("C035:16"); typ("C029:C1")
if what == "fill":
    # 18 FB 08 C2 30 A9 AA AA A2 00 00 9F 00 20 01 E8 E8 E0 00 7D D0 F5 E2 30 28 FB 60
    # clc xce php rep #$30 lda #$AAAA ldx #0 : sta $012000,x inx inx cpx #$7D00 bne : sep #$30 plp sec xce rts
    typ("300:18 FB 08 C2 30 A9 AA AA A2 00 00 9F 00 20 01 E8 E8 E0 00 7D D0 F5 E2 30 28 FB 60")
    c.cmd("slotcap clear", 2.0)
    typ("300G", 4.0)
elif what == "mix":
    # the same loop with, per pair of posted writes, an E1 read (LDA $E12000,X) and an I/O read (LDA $C022):
    # 18 FB 08 C2 30 A9 AA AA A2 00 00 9F 00 20 01 BF 00 20 E1 AD 22 C0 A9 AA AA E8 E8 E0 00 7D D0 EB E2 30 28 FB 60
    typ("300:18 FB 08 C2 30 A9 AA AA A2 00 00 9F 00 20 01 BF 00 20 E1 AD 22 C0 A9 AA AA E8 E8 E0 00 7D D0 EB E2 30 28 FB 60")
    c.cmd("slotcap clear", 2.0)
    typ("300G", 6.0)
after = cap(); print("after:", after)
if isinstance(after, dict) and isinstance(before, dict):
    print("delta: " + " ".join(f"{k} {after[k]-before[k]}" for k in after))
print(c.cmd("screen", 3.0))
c.close()
