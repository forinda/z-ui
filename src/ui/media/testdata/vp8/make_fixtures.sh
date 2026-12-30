#!/bin/sh
# #985: VP8 videos (ffmpeg 8's libvpx) and the MD5 of each shown frame's YUV 4:2:0 planes as ffmpeg decodes them
# (frames.txt: file, frame number, md5), which the tests compare against. Run from this folder.
set -e
enc() { # name, size, frames, source, encoder options...
  n=$1; s=$2; f=$3; src=$4; shift 4
  ffmpeg -v error -y -f lavfi -i "$src=size=$s:rate=25" -frames:v "$f" -c:v libvpx "$@" \
    -fflags +bitexact -map_metadata -1 "$n.webm"
}
enc motion 64x48 12 testsrc2 -g 60 -b:v 200k
# Two passes, so libvpx makes a hidden alt-ref frame (the second packet, not shown).
T=$(mktemp -d)
for p in 1 2; do
  enc altref 80x64 24 testsrc2 -g 60 -b:v 150k -auto-alt-ref 1 -lag-in-frames 16 -arnr-maxframes 5 -arnr-strength 3 \
    -pass $p -passlogfile "$T/pass"
done
rm -r "$T"
enc odd 70x46 10 testsrc2 -g 60 -b:v 100k
enc parts 96x80 8 testsrc2 -g 60 -b:v 300k -slices 4
enc resilient 64x48 10 testsrc2 -g 60 -b:v 100k -error-resilient 1 -deadline realtime -cpu-used 8
enc bilinear 64x64 10 mandelbrot -g 60 -b:v 150k -profile:v 1
enc bilinear2 64x64 10 mandelbrot -g 60 -b:v 150k -profile:v 2
enc fullpel 64x64 10 mandelbrot -g 60 -b:v 150k -profile:v 3
enc mandel 64x64 12 mandelbrot -g 60 -b:v 80k -qmin 4 -qmax 60 -sharpness 3
# Each decode checked before its sums are written (a pipe's status is its last command's), frames.txt
# replaced only once every fixture has decoded.
L=$(mktemp -d)
: > "$L/frames.txt"
for f in motion altref odd parts resilient bilinear bilinear2 fullpel mandel; do
  ffmpeg -v error -c:v vp8 -i "$f.webm" -f framemd5 - > "$L/md5.txt"
  awk -v f="$f" '!/^#/ { c++; print f, c-1, $6 }' "$L/md5.txt" >> "$L/frames.txt"
done
mv "$L/frames.txt" frames.txt
rm -r "$L"
