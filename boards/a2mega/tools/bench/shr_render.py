# render a dump of SHR lines (160 B/line, 640 mode, standard 640 palette) to PNG, 3x scaled, and list odd bytes
import sys
from PIL import Image
from collections import Counter
fn, l0, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
d = open(fn, "rb").read(); n = len(d)//160
pal = [(0,0,0),(255,0,0),(0,255,0),(255,255,255), (0,0,0),(0,0,255),(255,255,0),(255,255,255),
       (0,0,0),(255,0,0),(0,255,0),(255,255,255), (0,0,0),(0,0,255),(255,255,0),(255,255,255)]
im = Image.new("RGB", (640, n))
px = im.load()
for y in range(n):
    for x in range(160):
        b = d[y*160+x]
        for p in range(4):
            v = (b >> (6-2*p)) & 3
            col = [8, 12, 0, 4][p] + v
            px[x*4+p, y] = pal[col]
im.resize((640*3, n*6), Image.NEAREST).save(out)
# per-line: dominant byte and deviations
for y in range(n):
    row = d[y*160:(y+1)*160]; c = Counter(row); dom, cnt = c.most_common(1)[0]
    odd = [(x, row[x]) for x in range(160) if row[x] != dom]
    if odd and cnt > 100:
        print(f"line {l0+y:3d}: dominant {dom:02X} x{cnt}, odd: " + " ".join(f"{x}:{v:02X}" for x, v in odd[:40]) + (" ..." if len(odd) > 40 else ""))
