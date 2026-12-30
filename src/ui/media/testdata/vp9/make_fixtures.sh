#!/bin/sh
# #986: VP9 videos (ffmpeg 8's libvpx-vp9) and the MD5 of each shown frame's planes as ffmpeg's own VP9 decoder
# gives them (frames.txt: file, frame number, md5), which the tests compare against. Run from this folder.
set -e
enc() { # name, size, frames, source, pixel format, encoder options...
  n=$1; s=$2; f=$3; src=$4; pf=$5; shift 5
  ffmpeg -v error -y -f lavfi -i "$src=size=$s:rate=25" -frames:v "$f" -pix_fmt "$pf" -c:v libvpx-vp9 "$@" \
    -fflags +bitexact -map_metadata -1 "$n.webm"
}
# Key frames only: intra prediction, transforms, the loop filter.
enc intra 64x48 4 mandelbrot yuv420p -g 1 -b:v 300k -deadline good -cpu-used 4
# Inter frames: motion vectors, the eight-tap filters, probability adaptation.
enc motion 64x48 12 testsrc2 yuv420p -g 60 -b:v 200k -deadline good -cpu-used 4
enc odd 70x46 8 testsrc2 yuv420p -g 60 -b:v 150k -deadline good -cpu-used 4
# Two passes: hidden alt-ref frames in superframes, compound prediction.
T=$(mktemp -d)
for p in 1 2; do
  enc altref 80x64 20 testsrc2 yuv420p -g 60 -b:v 150k -auto-alt-ref 1 -lag-in-frames 16 -pass $p -passlogfile "$T/pass"
done
rm -r "$T"
# Two tile columns (each at least 256 px wide).
enc tiles 528x64 4 testsrc2 yuv420p -g 60 -b:v 300k -tile-columns 1 -deadline good -cpu-used 8
enc lossless 64x48 4 testsrc2 yuv420p -g 60 -lossless 1 -deadline good -cpu-used 8
enc resilient 64x48 8 testsrc2 yuv420p -g 60 -b:v 150k -error-resilient 1 -deadline realtime -cpu-used 8
# Cyclic refresh: segmentation, realtime.
enc segments 64x48 10 mandelbrot yuv420p -g 60 -b:v 100k -aq-mode 3 -deadline realtime -cpu-used 8
# Profile 2: 10 bits.
enc deep 64x48 6 testsrc2 yuv420p10le -g 60 -b:v 200k -deadline good -cpu-used 4
# Each decode checked before its sums are written (a pipe's status is its last command's), frames.txt
# replaced only once every fixture has decoded.
L=$(mktemp -d)
: > "$L/frames.txt"
for f in intra motion odd altref tiles lossless resilient segments deep; do
  ffmpeg -v error -c:v vp9 -i "$f.webm" -f framemd5 - > "$L/md5.txt"
  awk -v f="$f" '!/^#/ { c++; print f, c-1, $6 }' "$L/md5.txt" >> "$L/frames.txt"
done
mv "$L/frames.txt" frames.txt
rm -r "$L"
