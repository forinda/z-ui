"""libopus's decode of an Ogg Opus file's packets, for zui's tests (#990): every packet after the two headers
decoded at the rate asked, the output untrimmed (pre-skip kept), as raw little-endian samples: s16, or f32 with
--float; with --lose N every Nth packet is taken as lost (decoded with no data, as long as it was). Run with python3 -I; it needs only libopus (ctypes) and reads the Ogg pages itself."""
import ctypes, ctypes.util, struct, sys

def packets(data):
    """Each Ogg packet's bytes, pages in order (one logical stream)."""
    out, cur, at = [], b"", 0
    while at + 27 <= len(data):
        assert data[at:at + 4] == b"OggS"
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

def main():
    path, rate, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    flt = "--float" in sys.argv
    lose = int(sys.argv[sys.argv.index("--lose") + 1]) if "--lose" in sys.argv else 0
    pk = packets(open(path, "rb").read())
    head = pk[0]
    assert head[:8] == b"OpusHead"
    channels = head[9]
    lib = ctypes.CDLL(ctypes.util.find_library("opus"))
    lib.opus_decoder_create.restype = ctypes.c_void_p
    err = ctypes.c_int()
    dec = lib.opus_decoder_create(rate, channels, ctypes.byref(err))
    assert err.value == 0
    frame = 5760 * rate // 48000
    res = bytearray()
    for i, p in enumerate(pk[2:]):
        if lose and (i + 1) % lose == 0:
            n = lib.opus_packet_get_nb_samples(p, len(p), rate)
            p = None
        else:
            n = frame
        if flt:
            buf = (ctypes.c_float * (frame * channels))()
            n = lib.opus_decode_float(ctypes.c_void_p(dec), p, len(p) if p else 0, buf, n, 0)
            assert n > 0
            res += struct.pack("<%df" % (n * channels), *buf[:n * channels])
        else:
            buf = (ctypes.c_short * (frame * channels))()
            n = lib.opus_decode(ctypes.c_void_p(dec), p, len(p) if p else 0, buf, n, 0)
            assert n > 0
            res += struct.pack("<%dh" % (n * channels), *buf[:n * channels])
    open(out, "wb").write(res)

main()
