# Writes the Netpbm fixtures and Pillow's decode of each as PNG (the
# expected pixels). Run here: python3 -I make_fixtures.py
from PIL import Image
w, h = 13, 7
rgb = Image.new('RGB', (w, h))
for y in range(h):
    for x in range(w):
        rgb.putpixel((x, y), (x * 19 % 256, y * 37 % 256, (x + y) * 11 % 256))
rgb.save('rgb.ppm')                                   # P6
rgb.convert('L').save('gray.pgm')                     # P5
rgb.convert('1').save('bits.pbm')                     # P4, rows padded to a byte
g16 = Image.new('I;16', (w, h))
for y in range(h):
    for x in range(w):
        g16.putpixel((x, y), x * 4000 + y * 300)
g16.save('gray16.pgm')                                # P5, maxval 65535
for name in ('rgb.ppm', 'gray.pgm', 'bits.pbm', 'gray16.pgm'):
    im = Image.open(name)
    if im.mode == 'I;16' or im.mode == 'I':
        # to 8 bits, rounded as Netpbm's pamdepth
        out = Image.new('L', im.size)
        out.putdata([(v * 255 + 32767) // 65535 for v in im.get_flattened_data()])
        im = out
    im.convert('RGBA').save(name.replace('.', '_') + '.png')

# Plain (ASCII) forms written here, comments in the headers; a maxval
# that isn't 255 or 65535 (samples scaled to 8 bits, rounded).
with open('plain.ppm', 'w') as f:
    f.write('P3\n# a comment\n3 2 # another\n1000\n')
    f.write('0 0 0  500 250 1000  1000 1000 1000\n7 8 9 999 1 0\n333 666 999\n')
with open('plain.pgm', 'w') as f:
    f.write('P2 4 2 15\n0 5 10 15\n15 10 5 0\n')
with open('plain.pbm', 'w') as f:
    f.write('P1\n5 2\n1 0 1 0 1\n01010\n')   # plain PBM digits need no spaces
for name in ('plain.ppm', 'plain.pgm', 'plain.pbm'):
    Image.open(name).convert('RGBA').save(name.replace('.', '_') + '.png')
