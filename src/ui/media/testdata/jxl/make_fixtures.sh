#!/bin/sh
# JPEG XL fixtures for src/ui/media/jxl/ (#974): sources drawn by ffmpeg's
# lavfi, encoded and decoded by ffmpeg 8's libjxl (0.11). Each .rgba is
# libjxl's decode of the .jxl beside it, straight RGBA bytes, rows top first.
set -e
ff() { ffmpeg -hide_banner -loglevel error -y "$@"; }
ff -f lavfi -i testsrc2=size=40x30:rate=1 -frames:v 1 -pix_fmt rgb24 src_rgb.png
ff -f lavfi -i "testsrc2=size=40x30:rate=1,format=rgba,geq=r='r(X,Y)':g='g(X,Y)':b='b(X,Y)':a='X*6'" -frames:v 1 src_rgba.png
ff -f lavfi -i mandelbrot=size=300x280:rate=1 -frames:v 1 -pix_fmt rgb24 src_big.png
ff -f lavfi -i testsrc2=size=33x17:rate=1 -frames:v 1 -pix_fmt gray src_grey.png
for n in rgb rgba big grey; do
	ff -i src_$n.png -c:v libjxl -distance 0 -effort 7 lossless_$n.jxl
	ff -i lossless_$n.jxl -f rawvideo -pix_fmt rgba lossless_$n.rgba
done
rm -f src_*.png
