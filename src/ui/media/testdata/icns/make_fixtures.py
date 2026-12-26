"""Makes the ICNS fixtures (#969) and their references.

Run from this folder: python3 -I make_fixtures.py. Writes the icons with
an ICNS writer of its own (Pillow's writes PNG entries only, of every
size), then reads each entry back with Pillow 12 and saves its RGBA bytes
as <file>-<size>[x<scale>].rgba, the reference.
"""
import io, random, struct
from PIL import Image

def picture(side, seed):
    """A gradient with flat bands (runs) and noise (literals), alpha too."""
    rnd = random.Random(seed)
    im = Image.new("RGBA", (side, side))
    px = im.load()
    for y in range(side):
        for x in range(side):
            if y < side // 3:  # flat: long runs
                c = (200, 40, 40, 255)
            elif y < 2 * side // 3:  # a gradient: short runs
                c = (x * 255 // max(side - 1, 1), y * 255 // side, 128, 255 - x * 200 // side)
            else:  # noise: literals
                c = (rnd.randrange(256), rnd.randrange(256), rnd.randrange(256), rnd.randrange(256))
            px[x, y] = c
    return im

def entry(kind, data):
    return kind + struct.pack(">I", len(data) + 8) + data

def icns(entries):
    body = b"".join(entries)
    return b"icns" + struct.pack(">I", len(body) + 8) + body

def png(im):
    b = io.BytesIO(); im.save(b, "PNG"); return b.getvalue()

def jp2(im):
    b = io.BytesIO(); im.save(b, "JPEG2000", irreversible=False); return b.getvalue()

def rle(channel):
    """Apple's PackBits-like code: 0..127 a literal of n+1, 128..255 a run of n-125."""
    out = bytearray(); i = 0; n = len(channel)
    while i < n:
        run = 1
        while i + run < n and run < 130 and channel[i + run] == channel[i]: run += 1
        if run >= 3:
            out += bytes([run + 125, channel[i]]); i += run
        else:
            j = i
            while j < n and j - i < 128 and not (j + 2 < n and channel[j] == channel[j + 1] == channel[j + 2]): j += 1
            out += bytes([j - i - 1]) + bytes(channel[i:j]); i = j
    return bytes(out)

def rgb_rle(im):
    r, g, b, _ = im.split()
    return b"".join(rle(c.tobytes()) for c in (r, g, b))

def mask(im):
    return im.split()[3].tobytes()

def reference(path, sizes):
    for s in sizes:
        im = Image.open(path)
        im.size = s[:2]
        im.load(scale=s[2])
        tag = f"{s[0]}" + (f"x{s[2]}" if len(s) == 3 and s[2] != 1 else "")
        open(path.replace(".icns", f"-{tag}.rgba"), "wb").write(im.convert("RGBA").tobytes())

# PNG entries, with a TOC and a version to skip.
p16, p32, p64, p128 = picture(16, 1), picture(32, 2), picture(64, 3), picture(128, 4)
open("png.icns", "wb").write(icns([
    entry(b"TOC ", b"icp4\x00\x00\x00\x00"), entry(b"icnV", struct.pack(">f", 1.0)),
    entry(b"icp4", png(p16)), entry(b"ic11", png(p32)), entry(b"icp6", png(p64)), entry(b"ic07", png(p128)),
]))
reference("png.icns", [(16, 16, 1), (16, 16, 2), (64, 64, 1), (128, 128, 1)])

# A JPEG 2000 entry.
open("jp2.icns", "wb").write(icns([entry(b"icp6", jp2(p64))]))
reference("jp2.icns", [(64, 64, 1)])

# The old RLE icons and their masks; the 48 one stored raw.
r16, r32, r48, r128 = picture(16, 5), picture(32, 6), picture(48, 7), picture(128, 8)
raw48 = r48.convert("RGB").tobytes()
open("rle.icns", "wb").write(icns([
    entry(b"is32", rgb_rle(r16)), entry(b"s8mk", mask(r16)),
    entry(b"il32", rgb_rle(r32)), entry(b"l8mk", mask(r32)),
    entry(b"ih32", raw48), entry(b"h8mk", mask(r48)),
    entry(b"it32", b"\x00\x00\x00\x00" + rgb_rle(r128)), entry(b"t8mk", mask(r128)),
]))
reference("rle.icns", [(16, 16, 1), (32, 32, 1), (48, 48, 1), (128, 128, 1)])
