# Writes the TIFF fixtures: some by Pillow 12.1.1 (libtiff 4.7), some by
# ffmpeg, some by hand below; and each one's decode by Pillow (libtiff)
# as <name>.png, the pixels expected. Run here: python3 -I make_fixtures.py
# (ffmpeg on the PATH for the YCbCr ones).
import struct, subprocess, zlib
from PIL import Image, ImageOps

W, H = 13, 9
rgb = Image.new('RGB', (W, H))
for y in range(H):
    for x in range(W):
        rgb.putpixel((x, y), (x * 19 % 256, y * 28 % 256, (x * y * 5) % 256))
big = rgb.resize((40, 24))  # JPEG: whole blocks and part ones

def save(name, im, **kw):
    im.save(name + '.tif', **kw)

save('lzw', rgb, compression='tiff_lzw')
save('lzw_pred', rgb, compression='tiff_lzw', tiffinfo={317: 2})
save('deflate_la', rgb.convert('LA'), compression='tiff_adobe_deflate')
save('packbits_p', rgb.quantize(12), compression='packbits')
save('jpeg', big, compression='jpeg')
save('g3', rgb.convert('1'), compression='group3')
save('g4', rgb.convert('1'), compression='group4')
save('ccitt_rle', rgb.convert('1'), compression='tiff_ccitt')
save('bits_raw', rgb.convert('1'))
save('cmyk', rgb.convert('CMYK'))
save('big_tiff', rgb, big_tiff=True)
save('rgba_lzw', rgb.convert('RGBA'), compression='tiff_lzw')
# Noise: LZW codes past 511, 1023 and 2047 and a clear (4096 codes).
import random
random.seed(963)
noise = Image.new('L', (90, 64))
noise.putdata([random.randrange(256) if random.random() < 0.6 else 7 for _ in range(90 * 64)])
save('lzw_big', noise, compression='tiff_lzw')

for fmt in ('yuv420p', 'yuv422p'):
    rgb.save('src.png')
    subprocess.run(['ffmpeg', '-loglevel', 'error', '-y', '-i', 'src.png', '-pix_fmt', fmt,
                    '-compression_algo', 'raw', f'{fmt}.tif'], check=True)
import os; os.remove('src.png')

def tiff(name, w, h, entries, chunks, big_endian=False):
    """A classic TIFF of `entries` (tag, type, values) whose strip or tile
    offsets (tags 273, 324) are filled in for `chunks`, written after."""
    e = '>' if big_endian else '<'
    sizes = {1: 1, 2: 1, 3: 2, 4: 4, 7: 1}
    codes = {1: 'B', 2: 'B', 3: 'H', 4: 'I', 7: 'B'}
    entries = sorted(entries + [(273 if 322 not in [t for t, _, _ in entries] else 324, 4, [0] * len(chunks)),
                                (279 if 322 not in [t for t, _, _ in entries] else 325, 4, [len(c) for c in chunks])])
    ifd_len = 2 + 12 * len(entries) + 4
    data_at = 8 + ifd_len
    extra = b''
    # Value blocks past 4 bytes after the IFD, then the chunks.
    blocks = {}
    for tag, typ, vals in entries:
        n = len(vals) * sizes[typ]
        if n > 4:
            blocks[tag] = data_at + len(extra)
            extra += struct.pack(e + codes[typ] * len(vals), *vals)
            if len(extra) % 2: extra += b'\0'
    chunk_at = data_at + len(extra)
    offsets = []
    for c in chunks:
        offsets.append(chunk_at)
        chunk_at += len(c)
    out = (b'MM\0*' if big_endian else b'II*\0') + struct.pack(e + 'I', 8) + struct.pack(e + 'H', len(entries))
    extra2 = b''
    for tag, typ, vals in entries:
        if tag in (273, 324): vals = offsets
        n = len(vals) * sizes[typ]
        if n > 4:
            # Rewrite the block with the right values (offsets now known).
            at = blocks[tag] - data_at
            blk = struct.pack(e + codes[typ] * len(vals), *vals)
            extra = extra[:at] + blk + extra[at + len(blk):]
            out += struct.pack(e + 'HHII', tag, typ, len(vals), blocks[tag])
        else:
            v = struct.pack(e + codes[typ] * len(vals), *vals).ljust(4, b'\0')
            out += struct.pack(e + 'HHI', tag, typ, len(vals)) + v
    out += struct.pack(e + 'I', 0) + extra + b''.join(chunks)
    open(name + '.tif', 'wb').write(out)

rgb_bytes = rgb.tobytes()
rows = [rgb_bytes[y * W * 3:(y + 1) * W * 3] for y in range(H)]
base = [(256, 3, [W]), (257, 3, [H]), (258, 3, [8, 8, 8]), (259, 3, [1]), (262, 3, [2]), (277, 3, [3])]

# Tiles of 16 × 16 (edge tiles padded), deflate: 3 across, 2 down.
TW, TH = 40, 24
trows = [big.tobytes()[y * TW * 3:(y + 1) * TW * 3] for y in range(TH)]
tiles = []
for ty in range(0, TH, 16):
    for tx in range(0, TW, 16):
        t = b''
        for y in range(16):
            row = trows[ty + y][tx * 3:(tx + 16) * 3] if ty + y < TH else b''
            t += row.ljust(16 * 3, b'\x07')
        tiles.append(zlib.compress(t))
tiff('tiled', TW, TH, [(256, 3, [TW]), (257, 3, [TH]), (258, 3, [8, 8, 8]), (259, 3, [8]), (262, 3, [2]), (277, 3, [3]), (322, 3, [16]), (323, 3, [16])], tiles)
# CMYK with black ink.
cmyk = bytes((x * 30 % 256, y * 25 % 256, (x + y) * 9 % 256, (x * y * 11) % 256)[i] for y in range(H) for x in range(W) for i in range(4))
tiff('cmyk_k', W, H, [(256, 3, [W]), (257, 3, [H]), (258, 3, [8, 8, 8, 8]), (259, 3, [1]), (262, 3, [5]), (277, 3, [4])], [cmyk])
# Planar (one plane a sample), two strips a plane.
planes = [bytes(rgb_bytes[i::3]) for i in range(3)]
strips = [p[: 5 * W] for p in planes for _ in (0,)] + []
strips = []
for p in planes:
    strips += [p[:5 * W], p[5 * W:]]
tiff('planar', W, H, base + [(278, 3, [5]), (284, 3, [2])], strips)
# Big-endian, 16 bits a sample, horizontal differencing, deflate.
r16 = []
for y in range(H):
    prev = [0, 0, 0]
    row = b''
    for x in range(W):
        px = rgb.getpixel((x, y))
        v = [px[0] * 257 + x, px[1] * 257, px[2] * 257 + y]
        d = [(v[i] - prev[i]) & 0xffff for i in range(3)]
        prev = v
        row += struct.pack('>HHH', *d)
    r16.append(row)
tiff('mm16_pred', W, H, [(256, 3, [W]), (257, 3, [H]), (258, 3, [16, 16, 16]), (259, 3, [8]), (262, 3, [2]), (277, 3, [3]), (317, 3, [2])],
     [zlib.compress(b''.join(r16))], big_endian=True)
# Orientation 6 (turned right), and associated and unassociated alpha.
tiff('orient6', W, H, base + [(274, 3, [6])], [rgb_bytes])
rgba = rgb.convert('RGBA')
for x in range(W):
    for y in range(H):
        r, g, b, _ = rgba.getpixel((x, y))
        rgba.putpixel((x, y), (r, g, b, (x * 20) % 256))
straight = rgba.tobytes()
pre = bytearray(straight)
for i in range(0, len(pre), 4):
    a = pre[i + 3]
    for k in range(3): pre[i + k] = (pre[i + k] * a + 127) // 255
rgba_base = [(256, 3, [W]), (257, 3, [H]), (258, 3, [8, 8, 8, 8]), (259, 3, [1]), (262, 3, [2]), (277, 3, [4])]
tiff('unassoc', W, H, rgba_base + [(338, 3, [2])], [straight])
tiff('assoc', W, H, rgba_base + [(338, 3, [1])], [bytes(pre)])
# 4-bit palette, 2-bit gray white-is-zero, bilevel with FillOrder 2.
pal = [(i * 4369, (15 - i) * 4369, (i * 7 % 16) * 4369) for i in range(16)]
cmap = [c[0] for c in pal] + [c[1] for c in pal] + [c[2] for c in pal]
p4 = b''
for y in range(H):
    vals = [(x + y) % 16 for x in range(W)] + [0]
    p4 += bytes(vals[i] << 4 | vals[i + 1] for i in range(0, W, 2))
# An old colour map of 8-bit values (libtiff's checkcmap: all under 256).
cmap8 = [c[0] >> 8 for c in pal] + [c[1] >> 8 for c in pal] + [c[2] >> 8 for c in pal]
tiff('pal4_8bit', W, H, [(256, 3, [W]), (257, 3, [H]), (258, 3, [4]), (259, 3, [1]), (262, 3, [3]), (320, 3, cmap8)], [p4])
tiff('pal4', W, H, [(256, 3, [W]), (257, 3, [H]), (258, 3, [4]), (259, 3, [1]), (262, 3, [3]), (320, 3, cmap)], [p4])
g2 = b''
for y in range(H):
    vals = [(x * y) % 4 for x in range(W)] + [0, 0, 0]
    g2 += bytes(vals[i] << 6 | vals[i + 1] << 4 | vals[i + 2] << 2 | vals[i + 3] for i in range(0, W, 4))
tiff('gray2_wiz', W, H, [(256, 3, [W]), (257, 3, [H]), (258, 3, [2]), (259, 3, [1]), (262, 3, [0])], [g2])
bits = rgb.convert('1').tobytes()
rev = bytes(int(f'{b:08b}'[::-1], 2) for b in bits)
tiff('fill2', W, H, [(256, 3, [W]), (257, 3, [H]), (258, 3, [1]), (259, 3, [1]), (262, 3, [1]), (266, 3, [2])], [rev])

def libtiff_rgba(src, out):
    """libtiff's own RGBA reader (TIFFReadRGBAImageOriented) through
    ctypes: Pillow converts YCbCr itself, without ReferenceBlackWhite."""
    import ctypes
    lib = ctypes.CDLL('libtiff.so.6')
    lib.TIFFOpen.restype = ctypes.c_void_p
    lib.TIFFOpen.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
    lib.TIFFGetField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p]
    lib.TIFFReadRGBAImageOriented.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
    lib.TIFFClose.argtypes = [ctypes.c_void_p]
    t = lib.TIFFOpen(src.encode(), b'r')
    w = ctypes.c_uint32(); h = ctypes.c_uint32()
    lib.TIFFGetField(t, 256, ctypes.byref(w)); lib.TIFFGetField(t, 257, ctypes.byref(h))
    buf = (ctypes.c_uint32 * (w.value * h.value))()
    assert lib.TIFFReadRGBAImageOriented(t, w.value, h.value, buf, 1, 0) == 1  # top left
    lib.TIFFClose(t)
    im = Image.new('RGBA', (w.value, h.value))
    im.putdata([(p & 255, p >> 8 & 255, p >> 16 & 255, p >> 24) for p in buf])  # opaque ones only
    im.save(out)

import glob
for f in sorted(glob.glob('*.tif')):
    if f.startswith('yuv') or f == 'pal4_8bit.tif':
        libtiff_rgba(f, f[:-4] + '.png')
        continue
    im = Image.open(f)
    im = ImageOps.exif_transpose(im) if f == 'orient6.tif' else im
    im.convert('RGBA').save(f[:-4] + '.png')
    print(f, im.mode, im.size)
