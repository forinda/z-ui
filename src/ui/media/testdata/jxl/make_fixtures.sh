#!/bin/sh
# JPEG XL fixtures for src/ui/media/jxl/ (#974): sources drawn by ffmpeg's
# lavfi, encoded and decoded by ffmpeg 8's libjxl (0.11). Each .rgba is
# libjxl's decode of the lossless .jxl beside it, straight RGBA bytes, rows
# top first; each lossy_*.png libjxl's decode of the lossy .jxl beside it.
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
# Lossy VarDCT: small (DCT 8x8 and smaller), smooth (gradients: LF
# smoothing), big (most transforms), two_groups (two LF groups across:
# smoothing over the frame), cfl (32x64 blocks with chroma from luma).
ff -f lavfi -i gradients=size=320x240:rate=1:seed=1 -frames:v 1 -pix_fmt rgb24 src_smooth.png
ff -f lavfi -i color=c=red:size=2120x64:rate=1 -frames:v 1 -pix_fmt rgb24 src_two_groups.png
ff -f lavfi -i testsrc2=size=2120x72:rate=1 -frames:v 1 -vf crop=448:72:0:0 -pix_fmt rgb24 src_cfl.png
lossy() {
	ff -i src_$1.png -c:v libjxl -distance $2 -effort 7 lossy_$3.jxl
	ff -i lossy_$3.jxl -pix_fmt rgb24 -pred mixed lossy_$3.png
}
cp src_rgb.png src_small.png
lossy small 1 small_d1
lossy small 3 small_d3
lossy smooth 3 smooth_d3
lossy big 1 big_d1
lossy two_groups 3 two_groups
lossy cfl 3 cfl
rm -f src_*.png
