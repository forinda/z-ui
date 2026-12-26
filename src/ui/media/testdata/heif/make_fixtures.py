"""Makes the HEIF fixtures (#975) and their references.

Run from this folder: python3 -I make_fixtures.py. A HEIF writer of its own
(ISO/IEC 23008-12, ISO/IEC 14496-12 boxes) puts JPEG-coded items (Annex H)
in files: one image, a 2 x 2 grid, an alpha auxiliary image, irot, imir and
clap, and an AV1 item zui has no codec for yet. Each reference
<name>.rgba is the primary image as Pillow 12 decodes the JPEGs and this
script places, turns, mirrors and crops them, straight RGBA, rows top first.
"""
import io, struct
from PIL import Image, ImageOps

def box(kind, payload):
    return struct.pack(">I", 8 + len(payload)) + kind + payload

def full(kind, version, flags, payload):
    return box(kind, bytes([version]) + flags.to_bytes(3, "big") + payload)

def picture(w, h, shift=0):
    im = Image.new("RGB", (w, h))
    px = im.load()
    for y in range(h):
        for x in range(w):
            px[x, y] = ((x * 255 // max(w - 1, 1) + shift) % 256, y * 255 // max(h - 1, 1), (x * y + shift) % 256)
    return im

def jpeg(im):
    b = io.BytesIO(); im.save(b, "JPEG", quality=90, subsampling=0); return b.getvalue()

class Item:
    def __init__(self, id, kind, data, props=(), hidden=False, in_idat=False, split=1):
        self.id, self.kind, self.data, self.props, self.hidden, self.in_idat, self.split = id, kind, data, list(props), hidden, in_idat, split

def heif(items, primary, props, refs=(), brands=(b"mif1", b"jpeg"), iloc_version=1, mdat="normal"):
    """mdat: "normal", "large" (a 64-bit size) or "zero" (a size of 0: to the file's end)."""
    """items: Item list; props: property boxes (1-based in ipma); refs: (kind, from, [to])."""
    ftyp = box(b"ftyp", brands[0] + b"\0\0\0\0" + b"".join(brands))
    hdlr = full(b"hdlr", 0, 0, b"\0\0\0\0pict" + b"\0" * 12 + b"\0")
    pitm = full(b"pitm", 0, 0, struct.pack(">H", primary))
    iinf = full(b"iinf", 0, 0, struct.pack(">H", len(items)) + b"".join(
        full(b"infe", 2, 1 if it.hidden else 0, struct.pack(">HH", it.id, 0) + it.kind + b"\0") for it in items))
    ipco = box(b"ipco", b"".join(props))
    ipma = full(b"ipma", 0, 0, struct.pack(">I", sum(1 for it in items if it.props)) + b"".join(
        struct.pack(">HB", it.id, len(it.props)) + bytes((0x80 if essential else 0) | index for index, essential in it.props)
        for it in items if it.props))
    iprp = box(b"iprp", ipco + ipma)
    iref = full(b"iref", 0, 0, b"".join(box(k, struct.pack(">HH", f, len(to)) + b"".join(struct.pack(">H", t) for t in to)) for k, f, to in refs)) if refs else b""
    idat_items = [it for it in items if it.in_idat]
    idat = box(b"idat", b"".join(it.data for it in idat_items)) if idat_items else b""

    def iloc(offsets):
        body = bytes([0x44, 0x00])  # offset_size 4, length_size 4; base_offset_size 0, index_size 0
        wide = ">I" if iloc_version == 2 else ">H"
        body += struct.pack(wide, len(items))
        for it in items:
            body += struct.pack(wide, it.id)
            if iloc_version >= 1: body += struct.pack(">H", 1 if it.in_idat else 0)
            cuts = [len(it.data) * k // it.split for k in range(it.split + 1)]
            body += struct.pack(">HH", 0, it.split) + b"".join(
                struct.pack(">II", offsets[it.id] + cuts[k], cuts[k + 1] - cuts[k]) for k in range(it.split))
        return full(b"iloc", iloc_version, 0, body)

    def meta(offsets):
        return full(b"meta", 0, 0, hdlr + pitm + iloc(offsets) + iinf + iref + iprp + idat)

    blank = {it.id: 0 for it in items}
    head = len(ftyp) + len(meta(blank)) + (16 if mdat == "large" else 8)  # the mdat's header
    offsets, at, idat_at = {}, head, 0
    for it in items:
        if it.in_idat:
            offsets[it.id] = idat_at; idat_at += len(it.data)
        else:
            offsets[it.id] = at; at += len(it.data)
    payload = b"".join(it.data for it in items if not it.in_idat)
    if mdat == "large":
        tail = struct.pack(">I", 1) + b"mdat" + struct.pack(">Q", 16 + len(payload)) + payload
    elif mdat == "zero":
        tail = struct.pack(">I", 0) + b"mdat" + payload
    else:
        tail = box(b"mdat", payload)
    return ftyp + meta(offsets) + tail

def ispe(w, h): return full(b"ispe", 0, 0, struct.pack(">II", w, h))
def irot(a): return box(b"irot", bytes([a]))
def imir(axis): return box(b"imir", bytes([axis]))
def clap(w, h, dx, dy): return box(b"clap", struct.pack(">IIIIiIiI", w, 1, h, 1, dx, 1, dy, 1))
AUX = b"urn:mpeg:mpegB:cicp:systems:auxiliary:alpha\0"
def auxc(): return full(b"auxC", 0, 0, AUX)

def decoded(data, mode="RGB"):
    return Image.open(io.BytesIO(data)).convert(mode)

def save(name, data, ref):
    open(name + ".heif", "wb").write(data)
    open(name + ".rgba", "wb").write(ref.convert("RGBA").tobytes())

# One JPEG item.
a = jpeg(picture(40, 24))
save("jpeg", heif([Item(1, b"jpeg", a, [(1, False)])], 1, [ispe(40, 24)]), decoded(a))

# The same JPEG in two extents, iloc version 2, a 64-bit mdat size; and an mdat
# of size 0, running to the file's end.
save("large", heif([Item(1, b"jpeg", a, [(1, False)], split=2)], 1, [ispe(40, 24)], iloc_version=2, mdat="large"), decoded(a))
save("tail", heif([Item(1, b"jpeg", a, [(1, False)])], 1, [ispe(40, 24)], mdat="zero"), decoded(a))

# A 2 x 2 grid of 32 x 16 tiles, output 60 x 30 (the right and bottom cut).
tiles = [jpeg(picture(32, 16, 60 * k)) for k in range(4)]
grid = bytes([0, 0, 1, 1]) + struct.pack(">HH", 60, 30)
items = [Item(1, b"grid", grid, [(1, False)], in_idat=True)] + [Item(2 + k, b"jpeg", t, [(2, False)], hidden=True) for k, t in enumerate(tiles)]
canvas = Image.new("RGB", (64, 32))
for k, t in enumerate(tiles): canvas.paste(decoded(t), ((k % 2) * 32, (k // 2) * 16))
save("grid", heif(items, 1, [ispe(60, 30), ispe(32, 16)], refs=[(b"dimg", 1, [2, 3, 4, 5])]), canvas.crop((0, 0, 60, 30)))

# An alpha auxiliary image.
c = jpeg(picture(24, 16, 30))
mask = Image.new("L", (24, 16))
mask.putdata([(x * 255 // 23) for y in range(16) for x in range(24)])
m = io.BytesIO(); mask.save(m, "JPEG", quality=95); m = m.getvalue()
items = [Item(1, b"jpeg", c, [(1, False)]), Item(2, b"jpeg", m, [(1, False), (2, True)], hidden=True)]
ref = decoded(c).convert("RGBA"); ref.putalpha(decoded(m, "L"))
save("alpha", heif(items, 1, [ispe(24, 16), auxc()], refs=[(b"auxl", 2, [1])]), ref)

# clap, then irot (a quarter anticlockwise), then imir 0: top to bottom, as
# libheif and ffmpeg read it (the 2017 text's "vertical axis").
d = jpeg(picture(40, 24, 90))
ref = decoded(d)
left = 40 // 2 - 2 - 30 // 2  # the clean aperture's centre 2 left of the picture's, 30 x 20
ref = ref.crop((left, 24 // 2 + 1 - 10, left + 30, 24 // 2 + 1 + 10))
ref = ref.rotate(90, expand=True)
ref = ImageOps.flip(ref)
save("turned", heif([Item(1, b"jpeg", d, [(1, False), (2, True), (3, True), (4, True)])], 1,
    [ispe(40, 24), clap(30, 20, -2, 1), irot(1), imir(0)], iloc_version=0), ref)

# An AV1 item: parsed, no codec yet.
av1c = box(b"av1C", bytes([0x81, 0x00, 0x0c, 0x00]))
open("av1.heif", "wb").write(heif([Item(1, b"av01", b"\x12\x00\x0a\x0b", [(1, False), (2, True)])], 1, [ispe(64, 48), av1c],
    brands=(b"avif", b"mif1", b"miaf")))

# Hostile: a grid whose tile is the grid itself; a grid of 3 x 3 tiles of 8192 x
# 8192 (one small JPEG named nine times) over 8192 x 8192: over the pixel cap
# before anything is decoded.
grid1 = bytes([0, 0, 0, 0]) + struct.pack(">HH", 40, 24)
open("cycle.heif", "wb").write(heif([Item(1, b"grid", grid1, [(1, False)], in_idat=True)], 1, [ispe(40, 24)], refs=[(b"dimg", 1, [1])]))
big = bytes([0, 0, 2, 2]) + struct.pack(">HH", 8192, 8192)
open("huge.heif", "wb").write(heif([Item(1, b"grid", big, [(1, False)], in_idat=True), Item(2, b"jpeg", a, [(2, False)], hidden=True)], 1,
    [ispe(8192, 8192), ispe(8192, 8192)], refs=[(b"dimg", 1, [2] * 9)]))

# Tiles of two sizes; the alpha premultiplied (prem); an alpha of another size;
# a colr ICC profile (its bytes a placeholder: not a profile, so not applied).
items = [Item(1, b"grid", grid, [(1, False)], in_idat=True)] + [Item(2 + k, b"jpeg", t, [(3 if k == 3 else 2, False)], hidden=True) for k, t in enumerate(tiles)]
open("mixed.heif", "wb").write(heif(items, 1, [ispe(60, 30), ispe(32, 16), ispe(31, 16)], refs=[(b"dimg", 1, [2, 3, 4, 5])]))
items = [Item(1, b"jpeg", c, [(1, False)]), Item(2, b"jpeg", m, [(1, False), (2, True)], hidden=True)]
rgb = decoded(c).tobytes(); al = decoded(m, "L").tobytes()
prem = b"".join(bytes([min(rgb[3 * i + k], al[i]) for k in range(3)] + [al[i]]) for i in range(24 * 16))
open("prem.heif", "wb").write(heif(items, 1, [ispe(24, 16), auxc()], refs=[(b"auxl", 2, [1]), (b"prem", 1, [2])]))
open("prem.rgba", "wb").write(prem)  # premultiplied already: each channel at most its alpha
small = io.BytesIO(); mask.resize((12, 8)).save(small, "JPEG", quality=95)
items = [Item(1, b"jpeg", c, [(1, False)]), Item(2, b"jpeg", small.getvalue(), [(3, False), (2, True)], hidden=True)]
open("alpha_size.heif", "wb").write(heif(items, 1, [ispe(24, 16), auxc(), ispe(12, 8)], refs=[(b"auxl", 2, [1])]))
open("colr.heif", "wb").write(heif([Item(1, b"jpeg", a, [(1, False), (2, False)])], 1, [ispe(40, 24), box(b"colr", b"prof" + b"not an ICC profile")]))

# Hostile: a 255 x 255 grid of 1 x 1 tiles, every one the same 1 x 1 JPEG padded
# to 4 KiB: few pixels, but the tiles' bytes 65,025 times the item's.
one = io.BytesIO(); Image.new("RGB", (1, 1), (9, 9, 9)).save(one, "JPEG"); one = one.getvalue() + b"\0" * (4096 - len(one.getvalue()))
many = bytes([0, 0, 254, 254]) + struct.pack(">HH", 255, 255)
open("refs.heif", "wb").write(heif([Item(1, b"grid", many, [(1, False)], in_idat=True), Item(2, b"jpeg", one, [(2, False)], hidden=True)], 1,
    [ispe(255, 255), ispe(1, 1)], refs=[(b"dimg", 1, [2] * 65025)]))
