#!/bin/sh
# AV1 inter fixtures (#987): short clips encoded by libaom, each frame's
# MD5 as dav1d decodes it, both through ffmpeg 8. Run in this folder.
set -e
vid() { # name lavfi-source frames pix_fmt encoder-options...
  name=$1; src=$2; n=$3; pix=$4; shift 4
  ffmpeg -nostdin -loglevel error -y -f lavfi -i "$src" -frames:v $n -pix_fmt $pix \
    -c:v libaom-av1 "$@" -f obu $name.obu
  ffmpeg -nostdin -loglevel error -y -c:v libdav1d -i $name.obu -f framemd5 -pix_fmt $pix - | grep -v '^#' > $name.md5
}
# One reference at a time, no hidden frames.
vid inter_basic "testsrc2=size=64x48:rate=25" 8 yuv420p -usage realtime -cpu-used 8 -lag-in-frames 0 -crf 30
# Hidden alt-refs, compound prediction, shown existing frames, every tool libaom's good mode tries.
vid inter_good "testsrc2=size=128x96:rate=25" 12 yuv420p -cpu-used 2 -lag-in-frames 12 -crf 32 -auto-alt-ref 1
vid inter_mandel "mandelbrot=size=160x112:rate=25" 10 yuv420p -cpu-used 1 -lag-in-frames 10 -crf 36
vid inter_10bit "testsrc2=size=96x64:rate=25" 8 yuv420p10le -cpu-used 4 -lag-in-frames 8 -crf 30
vid inter_tiles "testsrc2=size=256x160:rate=25" 6 yuv420p -cpu-used 5 -lag-in-frames 6 -crf 34 -tiles 2x2
vid inter_grain "testsrc2=size=96x64:rate=25,noise=alls=20:allf=t" 6 yuv420p -cpu-used 5 -lag-in-frames 0 -crf 30 -denoise-noise-level 20
# Scaled references and superres: SVT-AV1 (libaom's resize isn't an option ffmpeg passes).
vid inter_resize "testsrc2=size=128x96:rate=25" 10 yuv420p -c:v libsvtav1 -preset 8 -crf 35 -svtav1-params resize-mode=3:resize-denom=12:log-level=0
vid inter_superres "testsrc2=size=128x96:rate=25" 10 yuv420p -c:v libsvtav1 -preset 8 -crf 35 -svtav1-params superres-mode=1:superres-denom=12:log-level=0
vid inter_svt "mandelbrot=size=144x96:rate=25" 12 yuv420p -c:v libsvtav1 -preset 4 -crf 40 -svtav1-params log-level=0
