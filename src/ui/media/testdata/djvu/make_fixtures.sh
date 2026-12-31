#!/bin/sh
# DjVu fixtures (#980), made by DjVuLibre 3.5.28's encoders (c44, cjb2, cpaldjvu, djvumake, djvm,
# djvused) from pictures made here (ffmpeg's test sources, glyphs.py, colour.py); the references by
# its ddjvu. Run from this folder with DjVuLibre's tools and ffmpeg on the PATH.
set -e
python3 -I glyphs.py 200 90 2 text.pbm
ffmpeg -nostdin -loglevel error -y -f lavfi -i testsrc2=size=96x64 -frames:v 1 photo.ppm
ffmpeg -nostdin -loglevel error -y -f lavfi -i mandelbrot=size=70x45 -frames:v 1 -pix_fmt gray gray.pgm
python3 -I - <<'PY'
import math
w = h = 40
px = bytes(max(0, min(255, int(128 + 100 * math.sin(x / 5.0) * math.cos(y / 7.0)))) for y in range(h) for x in range(w))
open('odd.pgm', 'wb').write(b"P5\n40 40\n255\n" + px)
PY
c44 photo.ppm photo.djvu                       # BG44 in three chunks
c44 -slice 74+13 photo.ppm photo_slices.djvu    # stopped short of the last slices
c44 gray.pgm gray.djvu                         # one component, 70 × 45: blocks cut at the edges
c44 -slice 99 odd.pgm odd.djvu                 # 99 slices in one chunk: every step down to 0
cjb2 text.pbm text.djvu                        # JB2 with refinement (records 1, 4, 7)
cjb2 -lossy text.pbm lossy.djvu                # JB2 with substitution
python3 -I colour.py text.pbm colour.ppm
cpaldjvu colour.ppm compound.djvu              # Sjbz, FGbz (a colour per blit), BG44 at 1/12
ffmpeg -nostdin -loglevel error -y -f lavfi -i testsrc2=size=64x32 -frames:v 1 -vf scale=50:23 bg.ppm
ffmpeg -nostdin -loglevel error -y -f lavfi -i mandelbrot=size=17x8 -frames:v 1 fg.ppm
c44 bg.ppm bg.djvu && c44 -slice 100 fg.ppm fg.djvu
djvuextract bg.djvu BG44=bg.iw4 && djvuextract fg.djvu BG44=fg.iw4 && djvuextract text.djvu Sjbz=mask.jb2
djvumake compound2.djvu INFO=200,90,300 Sjbz=mask.jb2 FG44=fg.iw4 BG44=bg.iw4   # FG44 at 1/12, BG44 at 1/4
djvm -c bundle.djvu text.djvu photo.djvu        # FORM:DJVM, two pages
bzz -e zones.sexp zones.bzz                     # BZZ alone: the text layer source
cp text.djvu zones.djvu && djvused zones.djvu -e 'select 1; set-txt zones.sexp' -s   # TXTz, every zone kind
ddjvu -format=ppm photo.djvu photo.ref.ppm
ddjvu -format=ppm photo_slices.djvu photo_slices.ref.ppm
ddjvu -format=ppm gray.djvu gray.ref.ppm
ddjvu -format=pgm odd.djvu odd.ref.pgm
ddjvu -format=pbm text.djvu text.ref.pbm
ddjvu -format=pbm lossy.djvu lossy.ref.pbm
ddjvu -format=ppm compound.djvu compound.ref.ppm
ddjvu -format=ppm compound2.djvu compound2.ref.ppm
rm -f text.pbm photo.ppm gray.pgm odd.pgm colour.ppm bg.ppm fg.ppm bg.djvu fg.djvu bg.iw4 fg.iw4 mask.jb2
# shared.djvu: two pages INCLuding one shared dictionary (FORM:DJVI with a Djbz). Its JB2 data was
# written by test_djvu.zig's writer (a library of two shapes; pages inheriting it, record 9, copying
# them), wrapped as FORM:DJVI by hand and as pages by `djvumake pN.djvu INFO=12,8,100 INCL=dict.iff
# Sjbz=pageN.jb2`, bundled by `djvm -c shared.djvu p1.djvu p2.djvu`; ddjvu drew shared1/2.ref.pbm.
# bgjp.djvu: a JPEG background at 1/4 under the mask (djvumake adds a black FGbz):
#   ffmpeg -f lavfi -i testsrc2=size=64x32 -frames:v 1 -vf scale=50:23 -q:v 3 bgjp.jpg
#   djvumake bgjp.djvu INFO=200,90,300 Sjbz=mask.jb2 BGjp=bgjp.jpg (no reference: ddjvu without libjpeg
#   leaves BGjp out)
# titled.djvu: the bundle with page titles (DIRM's title flag and strings):
cp bundle.djvu titled.djvu; djvused titled.djvu -e 'select 1; set-page-title Intro; select 2; set-page-title Photo' -s
# xorshift.bzz: bzz -e of 6000 bytes of xorshift32 (seed 0x2545F491; 'a' + x % 23, every third x % 7),
# as bzz.zig's test makes them again.
