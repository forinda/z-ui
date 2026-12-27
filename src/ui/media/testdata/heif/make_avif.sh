#!/bin/sh
# AVIF fixtures (#976): AV1 stills by libaom, read back by ffmpeg 8 (dav1d,
# then swscale's bilinear chroma, accurate rounding) as each <name>.rgba.
# Run in this folder; make_avif.py puts the alpha and grid files together.
set -e
T=$(mktemp -d)
dec() { ffmpeg -nostdin -loglevel error -y -i "$1" -sws_flags bilinear+accurate_rnd+full_chroma_int -pix_fmt rgba -f rawvideo "$2"; }
avif() { # name source pix_fmt options...
  name=$1; src=$2; pix=$3; shift 3
  ffmpeg -nostdin -loglevel error -y -f lavfi -i "$src" -frames:v 1 -pix_fmt $pix \
    -c:v libaom-av1 -still-picture 1 -cpu-used 6 "$@" -f avif $name.avif
  dec $name.avif $name.rgba
}
obu() { # file source pix_fmt options...
  file=$1; src=$2; pix=$3; shift 3
  ffmpeg -nostdin -loglevel error -y -f lavfi -i "$src" -frames:v 1 -pix_fmt $pix \
    -c:v libaom-av1 -still-picture 1 -cpu-used 6 "$@" -f obu $file
}
avif basic "testsrc2=size=80x56" yuv420p -crf 28
avif hbd10 "mandelbrot=size=72x40" yuv420p10le -crf 30
avif full709 "testsrc2=size=48x32" yuv444p -crf 26 -color_range pc -colorspace bt709 -color_primaries bt709 -color_trc bt709
avif mono "mandelbrot=size=40x24" gray -crf 30
# alpha: a colour item and an alpha item, its gray a ramp across.
obu $T/color.obu "testsrc2=size=64x48" yuv420p -crf 28
obu $T/alpha.obu "nullsrc=size=64x48,geq=lum='X*4':cb=128:cr=128,format=gray" gray -crf 20
dec $T/color.obu $T/color.rgba
ffmpeg -nostdin -loglevel error -y -i $T/alpha.obu -f rawvideo -pix_fmt gray $T/alpha.gray
# grid: four tiles of 32 x 24, each its quarter of a 64 x 48 picture.
for i in 0 1 2 3; do
  obu $T/tile$i.obu "testsrc2=size=64x48,crop=32:24:$(( (i % 2) * 32 )):$(( (i / 2) * 24 ))" yuv420p -crf 28
  dec $T/tile$i.obu $T/tile$i.rgba
done
python3 -I make_avif.py $T
rm -r $T
