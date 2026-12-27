"""Puts AVIF files together from AV1 OBUs (#976): alpha_av1.avif (a colour
item, an alpha auxiliary item: auxl, auxC) and grid.avif (a 2 x 2 grid of
AV1 tiles). Their references from ffmpeg's decodes of the items, put
together here. Run by make_avif.sh: python3 -I make_avif.py <dir>."""
import struct, sys

D = sys.argv[1]

def box(kind, payload):
    return struct.pack(">I", 8 + len(payload)) + kind + payload

def full(kind, version, flags, payload):
    return box(kind, bytes([version]) + flags.to_bytes(3, "big") + payload)

def read(name):
    return open(f"{D}/{name}", "rb").read()

def obus(data):
    """The OBUs past the temporal delimiter (AVIF items have none)."""
    out, at = b"", 0
    while at < len(data):
        head = data[at]; kind = (head >> 3) & 15; ext = (head >> 2) & 1
        p = at + 1 + ext; size = shift = 0
        while True:
            b = data[p]; p += 1; size |= (b & 127) << shift; shift += 7
            if b < 128: break
        if kind != 2: out += data[at:p + size]
        at = p + size
    return out

def avif(items, primary, props, refs=()):
    """items: (id, kind, data, [(prop index, essential)], hidden)."""
    ftyp = box(b"ftyp", b"avif\0\0\0\0avifmif1miaf")
    hdlr = full(b"hdlr", 0, 0, b"\0\0\0\0pict" + b"\0" * 13)
    pitm = full(b"pitm", 0, 0, struct.pack(">H", primary))
    iinf = full(b"iinf", 0, 0, struct.pack(">H", len(items)) + b"".join(
        full(b"infe", 2, 1 if hidden else 0, struct.pack(">HH", id, 0) + kind + b"\0") for id, kind, _, _, hidden in items))
    ipma = full(b"ipma", 0, 0, struct.pack(">I", len(items)) + b"".join(
        struct.pack(">HB", id, len(ps)) + bytes((0x80 if e else 0) | i for i, e in ps) for id, _, _, ps, _ in items))
    iprp = box(b"iprp", box(b"ipco", b"".join(props)) + ipma)
    iref = full(b"iref", 0, 0, b"".join(box(k, struct.pack(">HH", f, len(to)) + b"".join(struct.pack(">H", t) for t in to)) for k, f, to in refs)) if refs else b""
    def meta(base):
        body = bytes([0x44, 0x00]) + struct.pack(">H", len(items))
        at = base
        for id, _, data, _, _ in items:
            body += struct.pack(">HHHHII", id, 0, 0, 1, at, len(data)); at += len(data)
        return full(b"meta", 0, 0, hdlr + pitm + full(b"iloc", 1, 0, body) + iinf + iprp + iref)
    head = len(ftyp) + len(meta(0)) + 8
    return ftyp + meta(head) + box(b"mdat", b"".join(d for _, _, d, _, _ in items))

ispe = lambda w, h: full(b"ispe", 0, 0, struct.pack(">II", w, h))
av1c = lambda mono: box(b"av1C", bytes([0x81, 0x00, 0x0c | (0x10 if mono else 0), 0x00]))
auxc = full(b"auxC", 0, 0, b"urn:mpeg:mpegB:cicp:systems:auxiliary:alpha\0")

# alpha: props 1 ispe, 2 av1C, 3 av1C mono, 4 auxC.
props = [ispe(64, 48), av1c(False), av1c(True), auxc]
open("alpha_av1.avif", "wb").write(avif(
    [(1, b"av01", obus(read("color.obu")), [(1, False), (2, True)], False),
     (2, b"av01", obus(read("alpha.obu")), [(1, False), (3, True), (4, True)], True)],
    1, props, [(b"auxl", 2, [1])]))
rgba = bytearray(read("color.rgba")); gray = read("alpha.gray")
for i, a in enumerate(gray):
    # The alpha OBUs say full range (ffmpeg's gray): taken as they are.
    rgba[4 * i + 3] = a
open("alpha_av1.rgba", "wb").write(rgba)

# grid: 1 the grid, 2..5 tiles. props 1 ispe 64x48, 2 ispe 32x24, 3 av1C.
grid = bytes([0, 0, 1, 1]) + struct.pack(">HH", 64, 48)
tiles = [(2 + i, b"av01", obus(read(f"tile{i}.obu")), [(2, False), (3, True)], True) for i in range(4)]
open("grid_av1.avif", "wb").write(avif([(1, b"grid", grid, [(1, False)], False)] + tiles, 1,
    [ispe(64, 48), ispe(32, 24), av1c(False)], [(b"dimg", 1, [2, 3, 4, 5])]))
out = bytearray(64 * 48 * 4)
for i in range(4):
    t = read(f"tile{i}.rgba"); x0 = (i % 2) * 32; y0 = (i // 2) * 24
    for y in range(24):
        at = ((y0 + y) * 64 + x0) * 4
        out[at:at + 32 * 4] = t[y * 32 * 4:(y + 1) * 32 * 4]
open("grid_av1.rgba", "wb").write(out)
