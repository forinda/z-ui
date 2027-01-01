"""A bilevel page of repeated glyph-like shapes (a tiny 5x7 font, scaled), as a PBM: JB2's symbols."""
import sys, random
font = {
 'A': ["01110","10001","10001","11111","10001","10001","10001"],
 'B': ["11110","10001","11110","10001","10001","10001","11110"],
 'C': ["01111","10000","10000","10000","10000","10000","01111"],
 'D': ["11110","10001","10001","10001","10001","10001","11110"],
 'E': ["11111","10000","11110","10000","10000","10000","11111"],
 'j': ["00001","00000","00011","00001","00001","10001","01110"],
}
w, h = int(sys.argv[1]), int(sys.argv[2]); s = int(sys.argv[3]); out = sys.argv[4]
rnd = random.Random(7)
px = [[0]*w for _ in range(h)]
y = 4
text = "ABCDE jEBCA DAB jACE BEAD CAB jade ACED BADE"
while y + 7*s + 2 < h:
    x = 3
    for ch in text:
        if ch == ' ': x += 3*s; continue
        g = font[ch.upper()] if ch.upper() in font else font['j']
        if x + 5*s >= w: break
        for r in range(7):
            for c in range(5):
                if g[r][c] == '1':
                    for dy in range(s):
                        for dx in range(s):
                            yy = y + r*s + dy + (1 if ch == 'j' else 0); xx = x + c*s + dx
                            if yy < h and xx < w and rnd.random() > 0.04: px[yy][xx] = 1
        x += 6*s
    y += 9*s
with open(out, 'wb') as f:
    f.write(b"P4\n%d %d\n" % (w, h))
    for row in px:
        b = bytearray()
        for i in range(0, w, 8):
            v = 0
            for j in range(8):
                v = (v << 1) | (row[i+j] if i+j < w else 0)
            b.append(v)
        f.write(bytes(b))
