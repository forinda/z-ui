# Writes the XPM and XBM fixtures; Pillow's decode of each XPM it reads
# as PNG (the expected pixels). Run here: python3 -I make_fixtures.py
from PIL import Image

# Two characters a pixel (one a space), hex colours, a hotspot, a comment
# (Pillow reads no None in a palette: the tests write that by hand).
w, h = 9, 5
keys = ['..', '#a', 'Zz', '  ', '+-']
colors = ['#000000', '#FF0000', '#00ff7f', '#123456', '#ffffff']
rows = []
for y in range(h):
    rows.append(''.join(keys[(x + y) % len(keys)] for x in range(w)))
with open('hex2.xpm', 'w') as f:
    f.write('/* XPM */\nstatic char * hex2_xpm[] = {\n/* width height ncolors cpp x_hot y_hot */\n')
    f.write(f'"{w} {h} {len(keys)} 2 4 2",\n')
    for k, c in zip(keys, colors):
        f.write(f'"{k}\tc {c}",\n')
    f.write(',\n'.join(f'"{r}"' for r in rows))
    f.write('};\n')
Image.open('hex2.xpm').convert('RGBA').save('hex2.png')

# One character a pixel, the other keys, names with spaces, gray levels.
with open('keys.xpm', 'w') as f:
    f.write('/* XPM */\nstatic const char *keys[] = {\n"6 1 6 1",\n')
    f.write('"a c light slate gray m black",\n')    # names with spaces
    f.write('"b m white g4 gray25 c LightSkyBlue",\n')  # c preferred over the others, any order
    f.write('"c g gray50 m white",\n')               # no c: g
    f.write('"d m white",\n')                        # mono alone
    f.write('"e c #fff s background",\n')            # #rgb, a symbolic name
    f.write('"f c #FFFF00000000",\n')                # 16 bits a channel
    f.write('"abcdef"\n};\n')

# XBM: Pillow writes its 1 (white) as set bits; X11 draws set bits black.
im = Image.new('1', (10, 3), 1)
for x, y in ((0, 0), (9, 2), (4, 1)):
    im.putpixel((x, y), 0)
im.save('pillow.xbm')
# X10's 16-bit words, a hotspot, a comment.
with open('x10.xbm', 'w') as f:
    f.write('/* X10 */\n#define x10_width 18\n#define x10_height 2\n#define x10_x_hot 1\n#define x10_y_hot 0\n')
    f.write('static short x10_bits[] = {\n   0x0001, 0x0002,\n   0x8003, 0x0001};\n')
