# SPDX-License-Identifier: MIT
# Writes the JPEG 2000 fixtures with Pillow (on OpenJPEG) and ffmpeg's own
# encoder, and OpenJPEG's decodes of them (through Pillow) as PNGs. See
# SOURCE.txt. Run from this folder: python3 -I make_fixtures.py
import io
import os
import struct
import subprocess
import tempfile

from PIL import Image


def picture(w, h, mode):
    """Gradients, edges and some noise: every wavelet band gets work."""
    seed = 12345
    bands = {"L": 1, "RGB": 3, "RGBA": 4}[mode]
    out = bytearray()
    for y in range(h):
        for x in range(w):
            seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
            noise = (seed >> 16) % 24
            edge = 90 if (x // 9 + y // 7) % 2 else 0
            px = [
                (x * 255 // max(w - 1, 1) + noise) % 256,
                (y * 255 // max(h - 1, 1) + edge) % 256,
                ((x + y) * 3 + noise * 2) % 256,
                min(255, 40 + x * 4 + y),
            ]
            out += bytes(px[:bands]) if bands > 1 else bytes([(px[0] + px[1]) // 2])
    return Image.frombytes(mode, (w, h), bytes(out))


def save(name, img, **opts):
    img.save(name, **opts)
    decoded(name)


def decoded(name):
    """OpenJPEG's decode, through Pillow, beside the file."""
    with Image.open(name) as im:
        im.load()
        base = os.path.splitext(name)[0]
        if im.mode == "I;16":
            data = im.tobytes("raw", "I;16B")
            open(base + ".raw", "wb").write(data)
        else:
            im.save(base + ".png")


def ffmpeg(name, img, *args):
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, "in.png")
        img.save(src)
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", src, "-frames:v", "1", *args, name], check=True)
    decoded(name)


def box(kind, body):
    return struct.pack(">I", 8 + len(body)) + kind + body


def jp2(codestream, w, h, nc, header_boxes, brand=b"jp2 "):
    """A JP2 file around a codestream, its header boxes written here."""
    ihdr = box(b"ihdr", struct.pack(">IIHBBBB", h, w, nc, 7, 7, 0, 0))
    out = box(b"jP  ", b"\r\n\x87\n")
    out += box(b"ftyp", brand + b"\0\0\0\0" + brand)
    out += box(b"jp2h", ihdr + b"".join(header_boxes))
    out += box(b"jp2c", codestream)
    return out


def codestream(img, **opts):
    buf = io.BytesIO()
    img.save(buf, "JPEG2000", no_jp2=True, **opts)
    return buf.getvalue()


gray = picture(32, 24, "L")
save("gray_r1.j2k", gray, num_resolutions=1)
save("gray.j2k", picture(64, 48, "L"), num_resolutions=6)
rgb = picture(64, 48, "RGB")
save("rgb.jp2", rgb, mct=1)
save("tiled.j2k", picture(75, 61, "RGB"), tile_size=(32, 32), offset=(5, 3), tile_offset=(2, 1), mct=1)
for order in ("LRCP", "RLCP", "RPCL", "PCRL", "CPRL"):
    save(
        "prog_%s.j2k" % order.lower(),
        picture(48, 40, "RGB"),
        progression=order,
        codeblock_size=(16, 16),
        precinct_size=(32, 32),
        quality_mode="rates",
        quality_layers=[40, 10, 0],
        num_resolutions=4,
        mct=1,
    )
save("layers.j2k", picture(40, 32, "RGB"), quality_mode="rates", quality_layers=[30, 8, 0], mct=1)
save("rgba.jp2", picture(40, 32, "RGBA"))
save("rgba.j2k", picture(40, 32, "RGBA"))
g16 = Image.new("I;16", (24, 16))
g16.frombytes(b"".join(struct.pack("<H", (x * 2741 + y * 977 + x * y * 31) & 0xFFFF) for y in range(16) for x in range(24)), "raw", "I;16")
save("gray16.j2k", g16)
save("rgb_lossy.jp2", picture(64, 48, "RGB"), irreversible=True, quality_mode="rates", quality_layers=[30, 12, 6], mct=1)
ffmpeg("yuv420.j2k", picture(48, 32, "RGB"), "-pix_fmt", "yuv420p", "-pred", "dwt53", "-format", "j2k")
ffmpeg("sop_eph.j2k", picture(40, 24, "RGB"), "-pix_fmt", "rgb24", "-pred", "dwt53", "-sop", "1", "-eph", "1", "-format", "j2k", "-tile_width", "16", "-tile_height", "16")
ffmpeg("pal8.jp2", picture(32, 16, "RGB").quantize(16), "-pix_fmt", "pal8", "-pred", "dwt53", "-format", "jp2")

# Header boxes Pillow doesn't write, around Pillow's codestreams.
cs_gray = codestream(gray)
pal = b"".join(bytes([i * 8, 255 - i * 8, (i * 37) % 256]) for i in range(32))
pclr = box(b"pclr", struct.pack(">HB", 32, 3) + bytes([7, 7, 7]) + pal)
cmap = box(b"cmap", b"".join(struct.pack(">HBB", 0, 1, c) for c in range(3)))
indices = gray.point(lambda v: v % 32)
open("pclr.jp2", "wb").write(jp2(codestream(indices), 32, 24, 1, [box(b"colr", struct.pack(">BbBI", 1, 0, 0, 16)), pclr, cmap]))
decoded("pclr.jp2")
cs_rgb = codestream(rgb, mct=0)
open("sycc.jp2", "wb").write(jp2(cs_rgb, 64, 48, 3, [box(b"colr", struct.pack(">BbBI", 1, 0, 0, 18))]))
decoded("sycc.jp2")

# The style fixtures (styles_*.j2k) are written by the test encoder in
# test_jpeg2000.zig (`styleStream`); OpenJPEG's decodes of them here.
for name in sorted(os.listdir(".")):
    if name.startswith("styles_") and name.endswith(".j2k"):
        decoded(name)
