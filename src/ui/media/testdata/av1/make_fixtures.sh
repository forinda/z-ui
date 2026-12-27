#!/bin/sh
# AV1 fixtures: still pictures encoded by libaom, decoded by dav1d, both
# through ffmpeg 8 (libaom 3.x, dav1d 1.x). Run in this folder.
# basic_420.obu came first: testsrc2 64x48, -crf 30 -cpu-used 8.
set -e
enc() { # name lavfi-source pix_fmt encoder-options...
  name=$1; src=$2; pix=$3; shift 3
  ffmpeg -nostdin -loglevel error -y -f lavfi -i "$src" -frames:v 1 -pix_fmt $pix \
    -c:v libaom-av1 -still-picture 1 -enable-intrabc 0 "$@" -f obu $name.obu
  ffmpeg -nostdin -loglevel error -y -c:v libdav1d -i $name.obu -f rawvideo -pix_fmt $pix $name.yuv
}
enc basic_420 "testsrc2=size=64x48" yuv420p -crf 30 -cpu-used 8
enc tiles_420 "mandelbrot=size=256x128" yuv420p -crf 24 -cpu-used 3 -tiles 2x2
enc hbd10_420 "testsrc2=size=96x80" yuv420p10le -crf 28 -cpu-used 4
enc hbd12_444 "mandelbrot=size=80x64" yuv444p12le -crf 30 -cpu-used 4
enc yuv422 "testsrc2=size=64x64" yuv422p -crf 28 -cpu-used 4
enc gray "mandelbrot=size=72x56" gray -crf 26 -cpu-used 4
enc lossless "testsrc2=size=48x40" yuv420p -cpu-used 4 -aom-params lossless=1
enc restore "mandelbrot=size=160x96" yuv420p -crf 40 -cpu-used 1 -enable-restoration 1
enc qm128 "mandelbrot=size=192x144" yuv420p -crf 30 -cpu-used 4 -aom-params enable-qm=1:qm-min=2:qm-max=10:sb-size=128
enc wiener128 "mandelbrot=size=160x128:start_scale=0.5" yuv420p -crf 50 -cpu-used 0 -enable-restoration 1
enc sb128_sct "testsrc2=size=160x128" yuv420p -crf 45 -cpu-used 0 -enable-restoration 1
enc sgr_noise "testsrc2=size=192x128,noise=alls=25:allf=t" yuv420p -crf 40 -cpu-used 2 -enable-restoration 1
enc sgr_luma "mandelbrot=size=192x128,noise=alls=15" yuv420p -crf 35 -cpu-used 0 -enable-restoration 1
enc deltaq "testsrc2=size=128x96" yuv420p -usage allintra -crf 30 -cpu-used 6 -aom-params deltaq-mode=3:aq-mode=1
enc txlargest "testsrc2=size=256x192" yuv420p -usage realtime -crf 30 -cpu-used 8 -aq-mode 3
