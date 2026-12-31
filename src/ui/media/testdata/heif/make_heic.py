"""Puts HEIC files together from HEVC streams (#977): one hvc1 item each, its hvcC holding the stream's
VPS, SPS and PPS and its data the rest, NAL units with 4-byte lengths (ISO/IEC 23008-12 Annex B,
ISO/IEC 14496-15 8.3.3). Run by make_heic.sh: python3 -I make_heic.py <dir>."""
import struct, sys

D = sys.argv[1]

def box(kind, payload):
    return struct.pack(">I", 8 + len(payload)) + kind + payload

def full(kind, version, flags, payload):
    return box(kind, bytes([version]) + flags.to_bytes(3, "big") + payload)

def nals(data):
    """Annex B's NAL units, start codes and trailing zeros dropped."""
    out, at = [], 0
    starts = []
    while True:
        i = data.find(b"\0\0\1", at)
        if i < 0: break
        starts.append(i + 3); at = i + 3
    for k, s in enumerate(starts):
        e = starts[k + 1] - 3 if k + 1 < len(starts) else len(data)
        n = data[s:e].rstrip(b"\0")
        if n: out.append(n)
    return out

def hvcc(params, sps):
    """HEVCDecoderConfigurationRecord: the SPS's profile, tier and level bytes, 4:2:0, the arrays."""
    ptl = sps[3:15]  # general profile_space .. level_idc, as escaped bytes (read by nobody here)
    head = bytes([1]) + ptl + struct.pack(">HBBBBHB", 0xF000, 0xFC, 0xFD, 0xF8, 0xF8, 0, 0x0F)
    arrays = b""
    for kind in (32, 33, 34):
        units = [n for n in params if (n[0] >> 1) & 63 == kind]
        arrays += bytes([0x80 | kind]) + struct.pack(">H", len(units)) + b"".join(struct.pack(">H", len(n)) + n for n in units)
    return head + bytes([3]) + arrays

def heic(w, h, stream):
    units = nals(stream)
    params = [n for n in units if 32 <= (n[0] >> 1) & 63 <= 34]
    sps = next(n for n in units if (n[0] >> 1) & 63 == 33)
    data = b"".join(struct.pack(">I", len(n)) + n for n in units if (n[0] >> 1) & 63 < 32)
    ftyp = box(b"ftyp", b"heic\0\0\0\0mif1heic")
    hdlr = full(b"hdlr", 0, 0, b"\0\0\0\0pict" + b"\0" * 13)
    pitm = full(b"pitm", 0, 0, struct.pack(">H", 1))
    iinf = full(b"iinf", 0, 0, struct.pack(">H", 1) + full(b"infe", 2, 0, struct.pack(">HH", 1, 0) + b"hvc1\0"))
    ipco = box(b"ipco", box(b"hvcC", hvcc(params, sps)) + full(b"ispe", 0, 0, struct.pack(">II", w, h)))
    ipma = full(b"ipma", 0, 0, struct.pack(">I", 1) + struct.pack(">HB", 1, 2) + bytes([0x81, 0x02]))
    iprp = box(b"iprp", ipco + ipma)
    def meta(off):
        iloc = full(b"iloc", 0, 0, struct.pack(">BBH", 0x44, 0x00, 1) + struct.pack(">HHHII", 1, 0, 1, off, len(data)))
        return full(b"meta", 0, 0, hdlr + pitm + iloc + iinf + iprp)
    m = meta(0)
    off = len(ftyp) + len(m) + 8
    return ftyp + meta(off) + box(b"mdat", data)

for name, w, h in (("basic_hevc", 80, 56), ("odd_hevc", 70, 46), ("hbd10_hevc", 72, 40)):
    open(f"{name}.heic", "wb").write(heic(w, h, open(f"{D}/{name}.265", "rb").read()))
