"""Packets of several Ogg Opus files spliced into one, for zui's tests (#990): `every` packets of each file in
turn, as long as any has some, under an OpusHead of `channels`, one packet a page. What the decoder meets when
a stream switches modes, rates and channel counts without the encoder smoothing it; at most `max` packets.
Run with python3 -I: splice.py out.opus channels every max in1.opus in2.opus ..."""
import struct, sys

def packets(data):
    out, cur, at = [], b"", 0
    while at + 27 <= len(data):
        nseg = data[at + 26]
        lace = data[at + 27:at + 27 + nseg]
        at += 27 + nseg
        for l in lace:
            cur += data[at:at + l]
            at += l
            if l < 255:
                out.append(cur)
                cur = b""
    return out

def samples(p):
    """A packet's length at 48 kHz from its TOC and frame count (RFC 6716 section 3.1)."""
    config, code = p[0] >> 3, p[0] & 3
    if config < 12:
        size = [480, 960, 1920, 2880][config & 3]
    elif config < 16:
        size = [480, 960][config & 1]
    else:
        size = [120, 240, 480, 960][config & 3]
    count = {0: 1, 1: 2, 2: 2, 3: p[1] & 0x3f if len(p) > 1 else 0}[code]
    return size * count

def crc(data):
    """Ogg's CRC-32: polynomial 0x04c11db7, not reflected, no final xor."""
    r = 0
    for b in data:
        r ^= b << 24
        for _ in range(8):
            r = ((r << 1) ^ 0x04c11db7) if r & 0x80000000 else r << 1
            r &= 0xffffffff
    return r

def page(seq, granule, flags, body):
    lace = bytearray()
    n = len(body)
    while n >= 255:
        lace.append(255)
        n -= 255
    lace.append(n)
    head = b"OggS" + bytes([0, flags]) + struct.pack("<qII", granule, 1, seq) + b"\0\0\0\0" + bytes([len(lace)]) + bytes(lace)
    p = bytearray(head + body)
    p[22:26] = struct.pack("<I", crc(bytes(p)))
    return bytes(p)

def main():
    out, channels, every, most = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
    streams = [packets(open(f, "rb").read())[2:] for f in sys.argv[5:]]
    spliced, at = [], 0
    while any(at < len(s) for s in streams):
        for s in streams:
            spliced += s[at:at + every]
        at += every
    spliced = spliced[:most]
    head = b"OpusHead" + bytes([1, channels]) + struct.pack("<HIhB", 0, 48000, 0, 0)
    tags = b"OpusTags" + struct.pack("<I", 3) + b"zui" + struct.pack("<I", 0)
    pages = [page(0, 0, 2, head), page(1, 0, 0, tags)]
    granule = 0
    for i, p in enumerate(spliced):
        granule += samples(p)
        pages.append(page(2 + i, granule, 4 if i == len(spliced) - 1 else 0, p))
    open(out, "wb").write(b"".join(pages))

if __name__ == "__main__":
    main()
