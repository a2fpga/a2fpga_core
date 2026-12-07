# Read the IIgs text page out of the video shadow through the debug reader over telnet (the slow
# route; the firmware's `screen` does the same in one command). usage: text_dump.py <host> [page2]
import sys, re, os, time
sys.path.insert(0, os.path.dirname(__file__))
from console import Console
host = sys.argv[1]; page2 = len(sys.argv) > 2
base = 0x50000 + ((0x800 if page2 else 0x400) >> 1)
c = Console(host)
def ch(code):
    x = code & 0x7F
    if code < 0x80:
        x &= 0x3F
        if x < 0x20: x += 0x40
    elif x < 0x20: x += 0x40
    return chr(x) if 0x20 <= x <= 0x7E else ' '
rows = []
for r in range(24):
    w = base + (((r & 7) * 0x80 + (r >> 3) * 0x28) >> 1)
    lines = [f"spireg 0x34 {w & 0xFF}", f"spireg 0x35 {(w >> 8) & 0xFF}", f"spireg 0x36 {(w >> 16) & 0x1F}"]
    for k in range(20): lines += ["spireg 0x37 1", "spireg 0x38", "spireg 0x3A"]   # even main, odd main
    for ln in lines: c.s.sendall(ln.encode() + b"\r")
    rx = b""; end = time.time() + 60; want = 40
    while time.time() < end:
        try: rx += c.s.recv(65536)
        except Exception: pass
        got = re.findall(rb"reg\[0x(38|3A)\] -> 0x([0-9A-F]{2})", rx)
        if len(got) >= want: break
    vals = [int(v, 16) for (_, v) in got[:40]]
    rows.append("".join(ch(v) for v in vals))
c.close()
for r in rows: print("|" + r + "|")
