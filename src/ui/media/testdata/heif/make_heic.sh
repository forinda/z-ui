#!/bin/sh
# HEIC fixtures (#977): HEVC stills by ffmpeg's libx265, read back by ffmpeg (its HEVC decoder, then
# swscale's bilinear chroma, accurate rounding) as each <name>.rgba; make_heic.py puts the items in HEIF.
set -e
T=$(mktemp -d)
dec() { ffmpeg -nostdin -loglevel error -y -i "$1" -sws_flags bilinear+accurate_rnd+full_chroma_int -pix_fmt rgba -f rawvideo "$2"; }
hevc() { # name source pix_fmt options...
  name=$1; src=$2; pix=$3; shift 3
  ffmpeg -nostdin -loglevel error -y -f lavfi -i "$src" -frames:v 1 -pix_fmt $pix \
    -c:v libx265 -x265-params "log-level=0:keyint=1$*" -f hevc $T/$name.265
  dec $T/$name.265 $name.rgba
}
hevc basic_hevc "testsrc2=size=80x56" yuv420p
hevc odd_hevc "testsrc2=size=70x46" yuv420p
hevc hbd10_hevc "mandelbrot=size=72x40" yuv420p10le
python3 -I make_heic.py $T
rm -r $T
