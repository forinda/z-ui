"""text.pbm coloured: the top half's glyphs red, the rest blue, on a pale yellow page (a PPM)."""
import sys
d = open(sys.argv[1], 'rb').read().split(b"\n", 2)
w, h = map(int, d[1].split()); bits = d[2]; stride = (w + 7) // 8
out = bytearray(b"P6\n%d %d\n255\n" % (w, h))
for y in range(h):
    for x in range(w):
        on = (bits[y * stride + x // 8] >> (7 - x % 8)) & 1
        out += bytes((200, 30, 30) if on and y < h // 2 else (30, 40, 190) if on else (250, 245, 210))
open(sys.argv[2], 'wb').write(out)
