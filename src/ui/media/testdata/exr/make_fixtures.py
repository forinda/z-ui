"""Writes OpenEXR fixtures (#971) with an encoder of its own: scanline
and tiled files, uncompressed, RLE, ZIPS, ZIP, PIZ (OpenEXR's wavelet
and Huffman coder, as ImfWav.cpp and ImfHuf.cpp write them) and PXR24.

Run from this folder: python3 -I make_fixtures.py
The references are ffmpeg's decodes (see SOURCE.txt), an implementation
apart from this one.
"""
import heapq, math, struct, zlib

W, H = 23, 37


def value(c, x, y):
    # Linear light from about -0.5 to 9, with flat stretches (runs).
    if c == "A":
        return round(((x * 7 + y * 3) % 23) / 22, 3)
    base = {"R": 0.37, "G": 1.9, "B": 7.1, "Y": 0.8}[c]
    if 5 <= x <= 9:
        return 0.25
    return round(base * math.sin(x / 5 + y / 7) ** 2 * (1 + x / 11) - (0.5 if (x + y) % 17 == 0 else 0), 4)


def half(v):
    return struct.pack("<e", v)


def f32(v):
    return struct.pack("<f", v)


TYPE_SIZE = {0: 4, 1: 2, 2: 4}


def sample(t, v):
    if t == 1:
        return half(v)
    if t == 2:
        return f32(v)
    return struct.pack("<I", max(0, int(v * 1000)))


def attr(name, typ, data):
    return name.encode() + b"\0" + typ.encode() + b"\0" + struct.pack("<i", len(data)) + data


def header(channels, compression, dw, disp, tiles=None, extra=b""):
    ch = b"".join(n.encode() + b"\0" + struct.pack("<iB3xii", t, 0, 1, 1) for n, t in channels) + b"\0"
    h = attr("channels", "chlist", ch)
    h += attr("compression", "compression", bytes([compression]))
    h += attr("dataWindow", "box2i", struct.pack("<4i", *dw))
    h += attr("displayWindow", "box2i", struct.pack("<4i", *disp))
    h += attr("lineOrder", "lineOrder", b"\0")
    h += attr("pixelAspectRatio", "float", f32(1))
    h += attr("screenWindowCenter", "v2f", f32(0) + f32(0))
    h += attr("screenWindowWidth", "float", f32(1))
    if tiles:
        h += attr("tiles", "tiledesc", struct.pack("<IIB", tiles[0], tiles[1], 0))
    return h + extra + b"\0"


# --- codecs ------------------------------------------------------------


def predict_interleave(raw):
    t1 = raw[0::2]
    t2 = raw[1::2]
    t = bytearray(t1 + t2)
    out = bytearray(t)
    for i in range(1, len(t)):
        out[i] = (t[i] - t[i - 1] + 128 + 256) % 256
    return bytes(out)


def rle(raw):
    out = bytearray()
    i = 0
    while i < len(raw):
        j = i
        while j + 1 < len(raw) and raw[j + 1] == raw[i] and j - i < 127:
            j += 1
        if j - i >= 2:
            out += bytes([j - i]) + raw[i : i + 1]
            i = j + 1
            continue
        j = i
        while j < len(raw) and j - i < 127 and not (j + 2 < len(raw) and raw[j] == raw[j + 1] == raw[j + 2]):
            j += 1
        if j == i:
            j = i + 1
        out += bytes([(256 - (j - i)) % 256]) + raw[i:j]
        i = j
    return bytes(out)


def float24(u):
    s = u & 0x80000000
    e = u & 0x7F800000
    m = u & 0x007FFFFF
    if e == 0x7F800000:
        if m:
            m >>= 8
            i = (e >> 8) | m | (m == 0)
        else:
            i = e >> 8
    else:
        i = ((e | m) + (m & 0x80)) >> 8
        if i >= 0x7F8000:
            i = (e | m) >> 8
    return (s >> 8) | i


def pxr24(raw, channels, nx, ny):
    out = bytearray()
    at = 0
    for _ in range(ny):
        for _, t in channels:
            size = TYPE_SIZE[t]
            vals = []
            for x in range(nx):
                b = raw[at : at + size]
                at += size
                if t == 1:
                    vals.append(struct.unpack("<H", b)[0])
                elif t == 2:
                    vals.append(float24(struct.unpack("<I", b)[0]))
                else:
                    vals.append(struct.unpack("<I", b)[0])
            nplanes = {0: 4, 1: 2, 2: 3}[t]
            mask = (1 << (8 * nplanes)) - 1
            prev = 0
            diffs = []
            for v in vals:
                diffs.append((v - prev) & mask)
                prev = v
            for p in range(nplanes):
                shift = 8 * (nplanes - 1 - p)
                out += bytes((d >> shift) & 255 for d in diffs)
    return zlib.compress(bytes(out))


# PIZ: OpenEXR's wavelet (ImfWav.cpp) and Huffman coder (ImfHuf.cpp).


def wenc14(a, b):
    a = a - 65536 if a >= 32768 else a
    b = b - 65536 if b >= 32768 else b
    m = (a + b) >> 1
    d = a - b
    return m & 0xFFFF, d & 0xFFFF


def wenc16(a, b):
    ao = (a + 32768) & 0xFFFF
    m = (ao + b) >> 1
    d = ao - b
    if d < 0:
        m = (m + 32768) & 0xFFFF
    return m, d & 0xFFFF


def wav2encode(buf, start, nx, ox, ny, oy, mx):
    enc = wenc14 if mx < (1 << 14) else wenc16
    n = min(nx, ny)
    p, p2 = 1, 2
    while p2 <= n:
        oy1, oy2, ox1, ox2 = oy * p, oy * p2, ox * p, ox * p2
        py = start
        ey = start + oy * (ny - p2)
        while py <= ey:
            px = py
            ex = py + ox * (nx - p2)
            while px <= ex:
                p01, p10 = px + ox1, px + oy1
                p11 = p10 + ox1
                i00, i01 = enc(buf[px], buf[p01])
                i10, i11 = enc(buf[p10], buf[p11])
                buf[px], buf[p10] = enc(i00, i10)
                buf[p01], buf[p11] = enc(i01, i11)
                px += ox2
            if nx & p:
                p10 = px + oy1
                i00, buf[p10] = enc(buf[px], buf[p10])
                buf[px] = i00
            py += oy2
        if ny & p:
            px = py
            ex = py + ox * (nx - p2)
            while px <= ex:
                p01 = px + ox1
                i00, buf[p01] = enc(buf[px], buf[p01])
                buf[px] = i00
                px += ox2
        p, p2 = p2, p2 << 1


class Bits:
    def __init__(self):
        self.out = bytearray()
        self.c = 0
        self.lc = 0

    def put(self, n, v):
        self.c = (self.c << n) | v
        self.lc += n
        while self.lc >= 8:
            self.lc -= 8
            self.out.append((self.c >> self.lc) & 255)
        self.c &= (1 << self.lc) - 1 if self.lc else 0

    def flush(self):
        if self.lc:
            self.out.append((self.c << (8 - self.lc)) & 255)


def lengths(freq):
    # Huffman code lengths (no length past 58 for data this small).
    heap = [(f, i, (i,)) for i, f in freq.items()]
    heapq.heapify(heap)
    depth = {i: 0 for i in freq}
    if len(heap) == 1:
        depth[heap[0][1]] = 1
        return depth
    k = 1 << 20
    while len(heap) > 1:
        f1, _, s1 = heapq.heappop(heap)
        f2, _, s2 = heapq.heappop(heap)
        for s in s1 + s2:
            depth[s] += 1
        heapq.heappush(heap, (f1 + f2, k, s1 + s2))
        k += 1
    return depth


def canonical(lens):
    n = [0] * 59
    for l in lens.values():
        n[l] += 1
    c = 0
    for i in range(58, 0, -1):
        nc = (c + n[i]) >> 1
        n[i] = c
        c = nc
    codes = {}
    for s in sorted(lens):
        l = lens[s]
        codes[s] = (n[l], l)
        n[l] += 1
    return codes


def huf_compress(raw):
    if not raw:
        return b""
    freq = {}
    for v in raw:
        freq[v] = freq.get(v, 0) + 1
    im = min(freq)
    iM = max(freq) + 1
    freq[iM] = 1  # the run symbol
    lens = lengths(freq)
    codes = canonical(lens)
    table = Bits()
    s = im
    while s <= iM:
        l = lens.get(s, 0)
        if l == 0:
            run = 1
            while s + run <= iM and lens.get(s + run, 0) == 0 and run < 255 + 6:
                run += 1
            if run >= 2:
                if run >= 6:
                    table.put(6, 63)
                    table.put(8, run - 6)
                else:
                    table.put(6, 59 + run - 2)
                s += run
                continue
        table.put(6, l)
        s += 1
    table.flush()
    data = Bits()

    def send(sym, count):
        code, l = codes[sym]
        rc, rl = codes[iM]
        if l + rl + 8 < l * count:
            data.put(l, code)
            data.put(rl, rc)
            data.put(8, count)
        else:
            for _ in range(count + 1):
                data.put(l, code)

    cur = raw[0]
    cs = 0
    for v in raw[1:]:
        if v == cur and cs < 255:
            cs += 1
        else:
            send(cur, cs)
            cs = 0
        cur = v
    send(cur, cs)
    nbits = len(data.out) * 8 + data.lc
    data.flush()
    return struct.pack("<5I", im, iM, len(table.out), nbits, 0) + bytes(table.out) + bytes(data.out)


def piz(raw, channels, nx, ny):
    # Planes of 16-bit words per channel.
    words = list(struct.unpack("<%dH" % (len(raw) // 2), raw))
    planes = []
    at = 0
    per = [nx * TYPE_SIZE[t] // 2 for _, t in channels]
    chans = [[] for _ in channels]
    for _ in range(ny):
        for k, n in enumerate(per):
            chans[k] += words[at : at + n]
            at += n
    data = [v for c in chans for v in c]
    used = set(data)
    bitmap = bytearray(8192)
    for v in used:
        bitmap[v >> 3] |= 1 << (v & 7)
    bitmap[0] &= ~1 & 255
    nz = [i for i in range(8192) if bitmap[i]]
    lut = {}
    k = 0
    for v in range(65536):
        if v == 0 or (bitmap[v >> 3] >> (v & 7)) & 1:
            lut[v] = k
            k += 1
    mx = k - 1
    data = [lut[v] for v in data]
    start = 0
    for (_, t), n in zip(channels, per):
        size = TYPE_SIZE[t] // 2
        for j in range(size):
            wav2encode(data, start + j, nx, size, ny, nx * size, mx)
        start += n * ny
    out = bytearray()
    if nz:
        out += struct.pack("<HH", nz[0], nz[-1]) + bitmap[nz[0] : nz[-1] + 1]
    else:
        out += struct.pack("<HH", 8191, 0)
    h = huf_compress(data)
    out += struct.pack("<i", len(h)) + h
    return bytes(out)


STORED = []
LINES = {0: 1, 1: 1, 2: 1, 3: 16, 4: 32, 5: 16}


def block(channels, xs, ys):
    out = bytearray()
    for y in ys:
        for n, t in channels:
            for x in xs:
                out += sample(t, value(n, x, y))
    return bytes(out)


def compress(comp, raw, channels, nx, ny):
    if comp == 0:
        return raw
    if comp == 1:
        return rle(predict_interleave(raw))
    if comp in (2, 3):
        return zlib.compress(predict_interleave(raw))
    if comp == 4:
        return piz(raw, channels, nx, ny)
    if comp == 5:
        return pxr24(raw, channels, nx, ny)


def write(name, channels, comp, tiles=None, dw=None, disp=None, flags=0, size=None):
    global W, H, value
    saved = (W, H, value)
    if size:
        W, H = size
        value = smooth
    try:
        write1(name, channels, comp, tiles, dw, disp, flags)
    finally:
        W, H, value = saved


def smooth(c, x, y):
    # Few values, in steps: the bitmap small, PIZ and PXR24 worth it.
    if c == "A":
        return 0.5 + ((x // 8) % 4) * 0.125
    k = {"R": 1, "G": 2, "B": 3, "Y": 1}[c]
    return 0.25 + ((x // 4) * k + (y // 3)) % 23 * (0.07 if c != "B" else 0.3)


def write1(name, channels, comp, tiles=None, dw=None, disp=None, flags=0):
    channels = sorted(channels)
    dw = dw or (0, 0, W - 1, H - 1)
    disp = disp or dw
    x0, y0, x1, y1 = dw
    hdr = header(channels, comp, dw, disp, tiles)
    chunks = []
    if tiles:
        tx, ty = tiles
        for j in range((y1 - y0 + ty) // ty):
            for i in range((x1 - x0 + tx) // tx):
                xs = range(x0 + i * tx, min(x1 + 1, x0 + (i + 1) * tx))
                ys = range(y0 + j * ty, min(y1 + 1, y0 + (j + 1) * ty))
                raw = block(channels, xs, ys)
                data = compress(comp, raw, channels, len(xs), len(ys))
                if len(data) >= len(raw):
                    data = raw
                    STORED.append(name)
                chunks.append(struct.pack("<4ii", i, j, 0, 0, len(data)) + data)
    else:
        lpb = LINES[comp]
        for y in range(y0, y1 + 1, lpb):
            ys = range(y, min(y1 + 1, y + lpb))
            raw = block(channels, range(x0, x1 + 1), ys)
            data = compress(comp, raw, channels, x1 - x0 + 1, len(ys))
            if len(data) >= len(raw):
                data = raw
                STORED.append(name)
            chunks.append(struct.pack("<ii", y, len(data)) + data)
    version = 2 | (0x200 if tiles else 0) | flags
    head = struct.pack("<II", 20000630, version) + hdr
    at = len(head) + 8 * len(chunks)
    table = b""
    for c in chunks:
        table += struct.pack("<Q", at)
        at += len(c)
    open(name + ".exr", "wb").write(head + table + b"".join(chunks))


RGBA_HALF = [("R", 1), ("G", 1), ("B", 1), ("A", 1)]
RGB_FLOAT = [("R", 2), ("G", 2), ("B", 2)]
write("piz_half", RGBA_HALF, 4)
write("piz_float", RGB_FLOAT, 4)
write("piz_smooth_half", RGBA_HALF, 4, size=(61, 45))
write("piz_smooth_float", RGB_FLOAT, 4, size=(61, 45))
write("piz_tiled_smooth", RGBA_HALF, 4, tiles=(32, 16), size=(61, 45))
write("pxr24_half", RGBA_HALF, 5)
write("pxr24_float", RGB_FLOAT, 5)
write("rle_half", RGBA_HALF, 1)
write("zips_float", [("R", 2), ("G", 2), ("B", 2), ("A", 2)], 2)
write("mixed", [("R", 1), ("G", 2), ("B", 1)], 3)
write("zip_y", [("Y", 1)], 3)
write("tiled_piz", RGBA_HALF, 4, tiles=(8, 16))
write("tiled_zip", RGB_FLOAT, 3, tiles=(16, 8))
# A data window inside a larger display window.
write("window", RGBA_HALF, 3, dw=(3, 4, W - 1, H - 1), disp=(0, 0, W + 2, H + 1))

print("chunks stored raw:", sorted(set(STORED)))
