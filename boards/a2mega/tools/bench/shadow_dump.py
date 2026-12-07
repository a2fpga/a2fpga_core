# Dump the HyperRAM video shadow (SHR bank E1 $2000+ bytes, LINEARIZE layout) through the
# debug reader (regs 0x34-0x3B) over the telnet ':' command line.  usage: shdump.py host line0 line1 out.bin
import socket, sys, time, re
host, l0, l1, out = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
MAIN = len(sys.argv) > 5 and sys.argv[5] == "main"
s = socket.create_connection((host, 23), timeout=10); s.settimeout(0.5)
def drain(t):
    b = b""; end = time.time() + t
    while time.time() < end:
        try: b += s.recv(65536)
        except socket.timeout: pass
    return b
drain(1.0); s.sendall(b":"); drain(0.5)
rx = b""
def cmd_batch(lines):
    """send lines (each + \\r), collect the reg[...] -> replies in order"""
    global rx
    for ln in lines: s.sendall(ln.encode() + b"\r")
    want = sum(1 for ln in lines if len(ln.split()) == 2)   # reads only
    got = []
    end = time.time() + 90
    while len(got) < want and time.time() < end:
        try: rx += s.recv(65536)
        except socket.timeout: pass
        m = re.findall(rb"reg\[0x([0-9A-F]{2})\] -> 0x([0-9A-F]{2})", rx)
        got = m
    if len(got) < want: raise SystemExit(f"short reply {len(got)}/{want}: {rx[-300:]}")
    rx = b""
    return [(int(a,16), int(b,16)) for a, b in got]
g0 = (l0*160) >> (2 if MAIN else 3); g1 = ((l1+1)*160) >> (2 if MAIN else 3)
data = bytearray(b"\0" * ((l1+1-l0)*160))
t0 = time.time()
G = 8   # groups per batch
for gb in range(g0, g1, G):
    ge = min(gb+G, g1)
    lines = []
    for g in range(gb, ge):
        w = 0x60000 + (g << 2) + (0 if MAIN else 2)
        lines += [f"spireg 0x34 {w & 0xFF}", f"spireg 0x35 {(w>>8)&0xFF}", f"spireg 0x36 {(w>>16)&0x1F}"]
        for k in range(1 if MAIN else 2):
            lines += ["spireg 0x37 1", "spireg 0x38", "spireg 0x39", "spireg 0x3A", "spireg 0x3B"]
    r = cmd_batch(lines)
    i = 0
    for g in range(gb, ge):
        for k in range(1 if MAIN else 2):
            vals = [v for (a, v) in r[i:i+4]]; regs = [a for (a, v) in r[i:i+4]]; i += 4
            assert regs == [0x38,0x39,0x3A,0x3B], regs
            for lane in range(4):
                o = ((g << 2) + lane) if MAIN else ((g << 3) + (lane << 1) + k)   # byte offset
                data[o - l0*160] = vals[lane]
    print(f"groups {gb}-{ge-1} done, {time.time()-t0:.0f}s", file=sys.stderr)
s.sendall(b"\x1b"); time.sleep(0.2); s.sendall(b"q"); s.close()
open(out, "wb").write(data)
