# Writes group4.bin, group3.bin (the strip of a TIFF that Pillow's libtiff
# codes) and rows.bits (the same 3000 x 6 image, rows packed MSB first,
# 1 = a pixel coded black). Python 3 and Pillow built with libtiff.
import io, random
from PIL import Image

random.seed(799)
W, H = 3000, 6
img = Image.new("1", (W, H), 0)
px = img.load()
for y in range(H):
    x = 0
    c = 0
    while x < W:
        r = random.choice([1, 2, 3, 5, 8, 17, 63, 64, 65, 130, 700, 1800, 2600]) if y % 2 else random.randint(1, 40)
        for i in range(x, min(W, x + r)):
            px[i, y] = 255 if c else 0
        x += r
        c ^= 1
for comp in ("group4", "group3"):
    b = io.BytesIO()
    img.save(b, "TIFF", compression=comp)
    t = Image.open(io.BytesIO(b.getvalue()))
    off, cnt = t.tag_v2[273][0], t.tag_v2[279][0]
    open(comp + ".bin", "wb").write(b.getvalue()[off:off + cnt])
out = bytearray()
for y in range(H):
    for x0 in range(0, W, 8):
        v = 0
        for x in range(x0, x0 + 8):
            v = v << 1 | (1 if x < W and px[x, y] else 0)
        out.append(v)
open("rows.bits", "wb").write(out)
