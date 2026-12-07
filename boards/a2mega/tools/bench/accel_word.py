# robust telemetry word read: N samples in one telnet session, print all, report the modal value
import socket, sys, time, re
from collections import Counter
host, n, N = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 6
s = socket.create_connection((host, 23), timeout=10); s.settimeout(0.3)
def drain(t):
    b=b""; e=time.time()+t
    while time.time()<e:
        try: b+=s.recv(65536)
        except socket.timeout: pass
    return b
drain(1.0); s.sendall(b":"); drain(0.4)
vals=[]
for attempt in range(N):
    lines = ["spireg 0x5F 23", f"spireg 0x4F {n}"] + [x for k in range(4) for x in (f"spireg 0x5F {24+k}", "spireg 0x4F")]
    for ln in lines: s.sendall(ln.encode()+b"\r")
    out = drain(2.0)
    v = [int(x,16) for x in re.findall(rb"reg\[0x4F\] -> 0x([0-9A-F]{2})", out)]
    if len(v) >= 4:
        b = v[-4:]; vals.append((b[2]<<24)|(b[1]<<16)|(b[0]<<8)|b[3])
s.sendall(b"\x1b"); time.sleep(0.2); s.sendall(b"q"); s.close()
c = Counter(vals)
print(f"word {n}: samples", [f"0x{x:08X}" for x in vals], "-> modal", (f"0x{c.most_common(1)[0][0]:08X} x{c.most_common(1)[0][1]}" if vals else "none"))
