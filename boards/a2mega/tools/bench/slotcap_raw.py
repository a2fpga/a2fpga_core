# Read the 24 window-58 bytes raw over telnet and decode them (independent of the firmware's
# formatter).  usage: slotcap_raw.py <host> [clear]
import sys, re, os
sys.path.insert(0, os.path.dirname(__file__))
from console import Console
host = sys.argv[1]; c = Console(host)
if len(sys.argv) > 2 and sys.argv[2] == "clear":
    c.cmd("spireg 0x5F 58", 0.3); c.cmd("spireg 0x4F 128", 0.3)
b = []
for i in range(24):
    c.cmd("spireg 0x5F 58", 0.2); c.cmd(f"spireg 0x4F {i}", 0.2)
    t = c.cmd("spireg 0x4F", 0.6)
    m = re.findall(r"reg\[0x4F\] -> 0x([0-9A-F]{2})", t)
    b.append(int(m[-1], 16) if m else -1)
t = c.cmd("slotcap", 1.5); c.close()
u24 = lambda o: b[o] | (b[o+1] << 8) | (b[o+2] << 16)
print("raw:", " ".join(f"{x:02X}" for x in b))
print(f"SEL {u24(0)} E1 {u24(3)} PUSH {u24(6)} NOSEL {u24(9)} LATE {u24(12)}")
f = b[18]; print(f"last !E1 6000-9FFF: addr {b[16]:02X}{b[15]:02X} data {b[17]:02X} flags {f:02X}: valid {f>>7&1} m2b0 {f>>6&1} aux {f>>5&1} lin {f>>4&1} @data m2sel_n {f>>3&1} m2b0 {f>>2&1}")
f = b[22]; print(f"last NOSEL:          addr {b[20]:02X}{b[19]:02X} data {b[21]:02X} flags {f:02X}: valid {f>>7&1} m2b0_r {f>>6&1} @data m2sel_n {f>>5&1} m2b0 {f>>4&1}")
print(f"text ss {b[23]:02X}")
print(re.sub(r"\s+", " ", t)[:200])
