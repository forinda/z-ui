"""Writes the PSD fixtures (#968), a PSD encoder of its own: the merged
image raw or PackBits, optional layers (a 1 x 1 layer, so the layer
section has records to skip), PSD (version 1) or PSB (version 2).

Run from this folder: python3 -I make_fixtures.py
Then the references: Pillow 12 decodes the 8-bit files (<name>.rgba),
ffmpeg the 16-bit ones (<name>.rgba too), each as straight RGBA.
"""
import struct

W, H = 13, 7

def be16(v): return struct.pack(">H", v)
def be32(v): return struct.pack(">I", v)
def be64(v): return struct.pack(">Q", v)

def packbits(row):
    out = bytearray()
    i = 0
    while i < len(row):
        j = i
        while j + 1 < len(row) and row[j + 1] == row[i] and j - i < 127:
            j += 1
        if j > i:
            out += bytes([257 - (j - i + 1) & 0xFF, row[i]])
            i = j + 1
            continue
        j = i
        while j < len(row) and j - i < 128 and not (j + 1 < len(row) and row[j + 1] == row[j]):
            j += 1
        if j == i:
            j = i + 1
        out += bytes([j - i - 1]) + bytes(row[i:j])
        i = j
    return bytes(out)

def resource(rid, data):
    d = b"8BIM" + be16(rid) + b"\0\0" + be32(len(data)) + data
    return d + (b"\0" if len(data) % 2 else b"")

def version_info(merged):
    name = "zui test".encode("utf-16-be")
    s = be32(len(name) // 2) + name
    return resource(1057, be32(1) + bytes([merged]) + s + s + be32(1))

def layers(psb, nchan, negative):
    # One 1 x 1 layer: its channels raw, one byte each.
    rec = struct.pack(">4i", 0, 0, 1, 1) + be16(nchan)
    for c in range(nchan):
        rec += struct.pack(">h", c - 1 if c == nchan - 1 and nchan == 4 else c)
        rec += (be64(3) if psb else be32(3))
    extra = be32(0) + be32(0) + b"\x01L\0\0"
    rec += b"8BIMnorm" + bytes([255, 0, 0, 0]) + be32(len(extra)) + extra
    chans = b"".join(be16(0) + bytes([c * 40]) for c in range(nchan))
    info = struct.pack(">h", -1 if negative else 1) + rec + chans
    if len(info) % 2:
        info += b"\0"
    info = (be64 if psb else be32)(len(info)) + info
    whole = info + be32(0)  # no global mask
    return (be64 if psb else be32)(len(whole)) + whole

def psd(name, mode, depth, planes, compression=1, psb=False, palette=b"", res=b"", layer_section=None):
    nchan = len(planes)
    out = b"8BPS" + be16(2 if psb else 1) + b"\0" * 6 + be16(nchan) + be32(H) + be32(W) + be16(depth) + be16(mode)
    out += be32(len(palette)) + palette
    res = res or version_info(1)
    out += be32(len(res)) + res
    if layer_section is None:
        out += (be64 if psb else be32)(0)
    else:
        out += layer_section
    row_bytes = (W * depth + 7) // 8
    rows = [[p[y * row_bytes:(y + 1) * row_bytes] for y in range(H)] for p in planes]
    if compression == 0:
        out += be16(0) + b"".join(b"".join(r) for r in rows)
    else:
        packed = [[packbits(r) for r in rs] for rs in rows]
        counts = b"".join((be32 if psb else be16)(len(r)) for rs in packed for r in rs)
        out += be16(1) + counts + b"".join(b"".join(rs) for rs in packed)
    open(name + ".psd", "wb").write(out)

def plane8(f):
    return bytes(f(x, y) & 255 for y in range(H) for x in range(W))

def plane16(f):
    return b"".join(be16(f(x, y) & 0xFFFF) for y in range(H) for x in range(W))

r8 = plane8(lambda x, y: x * 255 // (W - 1))
g8 = plane8(lambda x, y: y * 255 // (H - 1))
b8 = plane8(lambda x, y: (x * y * 9) % 256 if x < 6 else 77)  # a run for PackBits
a8 = plane8(lambda x, y: (x * 37 + y * 11) % 256)

psd("rgb_raw", 3, 8, [r8, g8, b8], compression=0)
psd("rgb_rle", 3, 8, [r8, g8, b8])
psd("gray", 1, 8, [g8])
psd("cmyk", 4, 8, [r8, g8, b8, a8])
pal = bytes(range(256)) + bytes(255 - i for i in range(256)) + bytes((i * 3) % 256 for i in range(256))
psd("indexed", 2, 8, [plane8(lambda x, y: x * 19 + y)], palette=pal)
bits = bytearray()
for y in range(H):
    v = 0
    row = 0
    for x in range(16):
        row = row << 1 | (1 if x < W and (x + y) % 3 == 0 else 0)
    bits += be16(row)
psd("bitmap", 0, 1, [bytes(bits)])
# Matted against white, as Photoshop writes a merged image with
# transparency (a negative layer count says so).
matte = lambda c, a: bytes((c[i] * a[i] + 255 * (255 - a[i]) + 127) // 255 for i in range(len(c)))
psd("rgba", 3, 8, [matte(r8, a8), matte(g8, a8), matte(b8, a8), a8], layer_section=layers(False, 4, True))
psd("gray16", 1, 16, [plane16(lambda x, y: x * 5000 + y * 300)], compression=0)
psd("rgb16", 3, 16, [plane16(lambda x, y: x * 5041), plane16(lambda x, y: y * 9000 + 7), plane16(lambda x, y: 0xFFFF - x * y * 600)])
psd("psb", 3, 8, [r8, g8, b8], psb=True, layer_section=layers(True, 3, False))
psd("no_composite", 3, 8, [r8, g8, b8], res=version_info(0))

from PIL import Image
for n in ["rgb_raw", "rgb_rle", "gray", "cmyk", "indexed", "rgba"]:
    im = Image.open(n + ".psd")
    im.load()
    open(n + ".rgba", "wb").write(im.convert("RGBA").tobytes())
    print(n, im.mode, im.size)
