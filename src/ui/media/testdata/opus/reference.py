"""libopus's decode of an Ogg Opus file's packets, for zui's tests (#990): every packet after the two headers
decoded at the rate asked, the output untrimmed (pre-skip kept), as raw little-endian samples: s16, or f32 with
--float; --channels N decodes to N channels; with --lose N every Nth packet is taken as lost (decoded with no data, as long as it was). Run with python3 -I; it needs only libopus (ctypes) and reads the Ogg pages itself. --lib PATH loads another
build: RFC 6716's own reference decoder (its Appendix A source built as a shared library), whose concealment zui
follows, where libopus 1.5's later concealment differs."""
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
    if "--channels" in sys.argv:
        # Decoded to another channel count than the header's (family 0 only): a stereo stream to mono is its mid.
        channels = int(sys.argv[sys.argv.index("--channels") + 1])
    lib = ctypes.CDLL(sys.argv[sys.argv.index("--lib") + 1] if "--lib" in sys.argv else ctypes.util.find_library("opus"))
    err = ctypes.c_int()
    if head[18] == 0:
        lib.opus_decoder_create.restype = ctypes.c_void_p
        dec = lib.opus_decoder_create(rate, channels, ctypes.byref(err))
        decode, decode_float = lib.opus_decode, lib.opus_decode_float
    else:
        # Channel mapping family 1 (RFC 7845 §5.1.1): libopus's multistream decoder, the header's table.
        lib.opus_multistream_decoder_create.restype = ctypes.c_void_p
        mapping = (ctypes.c_ubyte * channels)(*head[21:21 + channels])
        dec = lib.opus_multistream_decoder_create(rate, channels, head[19], head[20], mapping, ctypes.byref(err))
        decode, decode_float = lib.opus_multistream_decode, lib.opus_multistream_decode_float
    assert err.value == 0
    frame = 5760 * rate // 48000
    res = bytearray()
    for i, p in enumerate(pk[2:]):
        if lose and (i + 1) % lose == 0:
            # A multistream packet's first stream: its length. (RFC 6716's 1.0 API has only the decoder's form.)
            if hasattr(lib, "opus_packet_get_nb_samples"):
                n = lib.opus_packet_get_nb_samples(p, len(p), rate)
            else:
                n = lib.opus_decoder_get_nb_samples(ctypes.c_void_p(dec), p, len(p))
            p = None
        else:
            n = frame
        if flt:
            buf = (ctypes.c_float * (frame * channels))()
            n = decode_float(ctypes.c_void_p(dec), p, len(p) if p else 0, buf, n, 0)
            assert n > 0
            res += struct.pack("<%df" % (n * channels), *buf[:n * channels])
        else:
            buf = (ctypes.c_short * (frame * channels))()
            n = decode(ctypes.c_void_p(dec), p, len(p) if p else 0, buf, n, 0)
            assert n > 0
            res += struct.pack("<%dh" % (n * channels), *buf[:n * channels])
    open(out, "wb").write(res)

main()
