#!/usr/bin/env python3
"""Encode one Opus stream whose modes change inside it, through the system's libopus (ctypes), into Ogg.

libopus writes a redundant CELT frame itself when its mode changes between SILK (or hybrid) and CELT in one
stream, the case spliced streams never have: the bitrate swings across the SILK/CELT line and the signal moves
between speech and music.

    python3 -I switch_encode.py <out.opus> <channels> <seconds>
"""
import ctypes, ctypes.util, math, random, struct, sys, os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from splice import page  # noqa: E402  (splice.py runs main() only as a script)


def main():
    out, channels, seconds = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
    lib = ctypes.CDLL(ctypes.util.find_library("opus"))
    lib.opus_encoder_create.restype = ctypes.c_void_p
    err = ctypes.c_int()
    enc = lib.opus_encoder_create(48000, channels, 2049, ctypes.byref(err))  # OPUS_APPLICATION_AUDIO
    assert err.value == 0
    ctl = lib.opus_encoder_ctl
    rnd = random.Random(990)
    frames = int(seconds * 50)
    pcm = (ctypes.c_float * (960 * channels))()
    buf = (ctypes.c_ubyte * 1500)()
    packets = []
    t = 0
    for i in range(frames):
        phase = (i // 6) % 4
        # 4002 OPUS_SET_BITRATE, 4024 OPUS_SET_SIGNAL (3001 voice, 3002 music)
        ctl(ctypes.c_void_p(enc), 4002, ctypes.c_int([10000, 96000, 16000, 64000][phase]))
        ctl(ctypes.c_void_p(enc), 4024, ctypes.c_int([3001, 3002, 3001, 3002][phase]))
        for k in range(960):
            v = 0.3 * math.sin(2 * math.pi * (180 + 40 * phase) * t / 48000) + 0.05 * (rnd.random() - 0.5)
            for c in range(channels):
                pcm[k * channels + c] = v * (1 - 0.3 * c)
            t += 1
        n = lib.opus_encode_float(ctypes.c_void_p(enc), pcm, 960, buf, 1500)
        assert n > 0
        packets.append(bytes(buf[:n]))
    head = b"OpusHead" + bytes([1, channels]) + struct.pack("<HIhB", 0, 48000, 0, 0)
    tags = b"OpusTags" + struct.pack("<I", 3) + b"zui" + struct.pack("<I", 0)
    pages = [page(0, 0, 2, head), page(1, 0, 0, tags)]
    for i, p in enumerate(packets):
        pages.append(page(2 + i, (i + 1) * 960, 4 if i == len(packets) - 1 else 0, p))
    open(out, "wb").write(b"".join(pages))


main()
