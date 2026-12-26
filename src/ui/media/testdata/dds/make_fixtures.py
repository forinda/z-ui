"""Makes the DDS fixtures (#970) and their decodes by Pillow.

Run from this folder: python3 -I make_fixtures.py
Pillow writes DXT1, DXT3, DXT5, BC5 and uncompressed files from a gradient;
the other formats are random blocks (each BC7 block forced to a mode in
turn) in a DX10 header, so Pillow's decoder is the reference. Each file's
decode is written beside it as raw RGBA (`<name>.rgba`).
"""
import random, struct
from PIL import Image

W, H = 13, 7
src = Image.new("RGBA", (W, H))
for y in range(H):
    for x in range(W):
        src.putpixel((x, y), (x * 255 // (W - 1), y * 255 // (H - 1), (x * y * 7) % 256, (x * 40 + y * 9) % 256))

def save_pillow():
    src.save("dxt1.dds", pixel_format="DXT1")
    src.save("dxt3.dds", pixel_format="DXT3")
    src.save("dxt5.dds", pixel_format="DXT5")
    src.convert("RGB").save("bc5.dds", pixel_format="BC5")
    src.save("rgba.dds")
    src.convert("RGB").save("rgb.dds")
    src.convert("L").save("l.dds")
    src.convert("LA").save("la.dds")

def header(w, h, fourcc, dxgi=None, linear=0, caps2=0, mips=0):
    flags = 0x1 | 0x2 | 0x4 | 0x1000 | 0x80000
    if mips: flags |= 0x20000
    pf = struct.pack("<II4sIIIII", 32, 0x4, fourcc, 0, 0, 0, 0, 0)
    caps = 0x1000 | (0x8 if caps2 else 0) | (0x400000 if mips else 0)
    hdr = struct.pack("<IIIIIII", 124, flags, h, w, linear, 0, mips) + b"\0" * 44 + pf + struct.pack("<IIIII", caps, caps2, 0, 0, 0)
    out = b"DDS " + hdr
    if fourcc == b"DX10":
        out += struct.pack("<IIIII", dxgi, 3, 0, 1, 0)
    return out

def blocks(n, size, rnd, force=None):
    out = bytearray()
    for i in range(n):
        b = bytearray(rnd.getrandbits(8) for _ in range(size))
        if force: force(i, b)
        out += b
    return bytes(out)

# Every partition of the partitioned modes (0: 16, 1, 2, 3, 7: 64),
# then the other modes in turn.
bc7_plan = [(m, p) for m, n in ((0, 16), (1, 64), (2, 64), (3, 64), (7, 64)) for p in range(n)]
bc7_bits = {0: 4, 1: 6, 2: 6, 3: 6, 7: 6}

def bc7_mode(i, b):
    m, p = bc7_plan[i] if i < len(bc7_plan) else ((4, 5, 6)[i % 3], None)
    v = int.from_bytes(b, "little")
    v &= ~((1 << (m + 1)) - 1)
    v |= 1 << m
    if p is not None:
        w = bc7_bits[m]
        v &= ~(((1 << w) - 1) << (m + 1))
        v |= p << (m + 1)
    b[:] = v.to_bytes(16, "little")

# The first 32 blocks a two-region mode each with partition i (the last
# 5 of the 82 header bits in every two-region mode).
bc6_two = [0, 1, 2, 6, 10, 14, 18, 22, 26, 30]

def bc6_part(i, b):
    if i >= 32:
        return
    v = int.from_bytes(b, "little")
    code = bc6_two[i % len(bc6_two)]
    bits = 2 if code < 2 else 5
    v &= ~((1 << bits) - 1)
    v |= code
    v &= ~(31 << 77)
    v |= i << 77
    b[:] = v.to_bytes(16, "little")

def crafted():
    rnd = random.Random(970)
    for name, fourcc, dxgi, size, w, h, force in [
        ("bc4.dds", b"ATI1", None, 8, 16, 8, None),
        ("bc5s.dds", b"DX10", 84, 16, 16, 8, None),
        ("bc7.dds", b"DX10", 98, 16, 80, 64, bc7_mode),
        ("bc7odd.dds", b"DX10", 98, 16, 13, 7, bc7_mode),
        ("bc6h.dds", b"DX10", 95, 16, 64, 32, bc6_part),
        ("bc6hs.dds", b"DX10", 96, 16, 64, 32, bc6_part),
    ]:
        n = ((w + 3) // 4) * ((h + 3) // 4)
        with open(name, "wb") as f:
            f.write(header(w, h, fourcc, dxgi, n * size) + blocks(n, size, rnd, force))
    # A cube map: six DXT1 faces, the first read.
    n = 4 * 2
    faces = b"".join(blocks(n, 8, rnd) for _ in range(6))
    with open("cube.dds", "wb") as f:
        f.write(header(13, 7, b"DXT1", None, n * 8, caps2=0x200 | 0xFC00) + faces)

save_pillow()
crafted()
import glob
for name in sorted(glob.glob("*.dds")):
    im = Image.open(name)
    im.load()
    rgba = im.convert("RGBA")
    open(name[:-4] + ".rgba", "wb").write(rgba.tobytes())
    print(name, im.mode, im.size)
