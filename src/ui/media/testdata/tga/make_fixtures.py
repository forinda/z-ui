# Writes the TGA fixtures and Pillow's decode of each as PNG (the
# expected pixels). Run here: python3 -I make_fixtures.py
import struct
from PIL import Image

w, h = 11, 6
rgba = Image.new('RGBA', (w, h))
for y in range(h):
    for x in range(w):
        # runs (the left half's rows alike) for RLE, alpha on the right
        rgba.putpixel((x, y), (200, 40, 90, 255) if x < 4 else (x * 23, y * 40, 255 - x * 9, 60 + x * 15))
files = {
    'rgba32': rgba, 'rgb24': rgba.convert('RGB'), 'gray8': rgba.convert('L'),
    'gray_alpha16': rgba.convert('LA'), 'pal8': rgba.convert('RGB').quantize(16),
}
for name, im in files.items():
    im.save(name + '.tga')
    im.save(name + '_rle.tga', compression='tga_rle')

def footer():
    return struct.pack('<II', 0, 0) + b'TRUEVISION-XFILE.\x00'

def tga(kind, depth, desc, data, cmap=b'', cmap_len=0, cmap_bits=0, width=4, height=2, ident=b''):
    head = struct.pack('<BBBHHBHHHHBB', len(ident), 1 if cmap_len else 0, kind, 0, cmap_len, cmap_bits, 0, 0, width, height, depth, desc)
    return head + ident + cmap + data

# 16 bits, 5-5-5 and an alpha bit (attribute bits 1), bottom-up, an id.
px16 = [0x7c00, 0x03e0, 0x001f, 0x7fff, 0x8000 | 0x4210, 0x0000, 0x8000 | 0x7c1f, 0x8000 | 0x2108]
open('bgra16.tga', 'wb').write(tga(2, 16, 0x01, b''.join(struct.pack('<H', p) for p in px16), ident=b'hand') + footer())
# 24 bits, top-down and right-to-left.
px24 = bytes(range(10, 34))
open('topright24.tga', 'wb').write(tga(2, 24, 0x30, px24) + footer())
# A 16-bit colour map (5-5-5 entries), 8-bit indices.
cmap = b''.join(struct.pack('<H', p) for p in (0x7c00, 0x03e0, 0x001f, 0x7fff))
open('cmap16.tga', 'wb').write(tga(1, 8, 0x20, bytes([0, 1, 2, 3, 3, 2, 1, 0]), cmap=cmap, cmap_len=4, cmap_bits=16) + footer())
# No footer: an old file, read only when named .tga.
open('old24.tga', 'wb').write(tga(2, 24, 0x20, px24))

for name in list(files) + [n + '_rle' for n in files] + ['bgra16', 'topright24', 'cmap16', 'old24']:
    Image.open(name + '.tga').convert('RGBA').save(name + '.png')
