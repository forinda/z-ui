#!/bin/sh
# H.264 test streams (#988) by ffmpeg's libx264, and ffmpeg's own decode of each as a frame MD5 per shown frame
# (`.md5`: ffmpeg -f framemd5, YUV 4:2:0 planes as stored, cropping applied). Run from this folder.
set -e
S="-f lavfi -i testsrc2=size=64x48:rate=25:duration=0.4"
M="-f lavfi -i mandelbrot=size=96x64:rate=25:end_pts=10 -t 0.48"
enc() { name=$1; shift; ffmpeg -nostdin -loglevel error -y "$@" -an -f h264 "$name.264"; ffmpeg -nostdin -loglevel error -y -i "$name.264" -f framemd5 -pix_fmt yuv420p "$name.md5"; }
# Constrained Baseline: CAVLC, I and P slices.
enc baseline $S -pix_fmt yuv420p -c:v libx264 -profile:v baseline -g 5 -preset medium
# Main: CABAC, B frames (spatial direct), several references.
enc main $S -pix_fmt yuv420p -c:v libx264 -profile:v main -bf 2 -refs 3 -g 10 -preset medium
# High: 8x8 transforms, weighted P, B-pyramid, temporal direct.
enc high $M -pix_fmt yuv420p -c:v libx264 -profile:v high -bf 3 -b_strategy 2 -refs 4 -x264-params "weightp=2:direct=temporal:b-pyramid=normal:8x8dct=1" -g 12
# High with CAVLC and scaling matrices (JVT's).
enc cqm $S -pix_fmt yuv420p -c:v libx264 -profile:v high -coder 0 -x264-params "cqm=jvt:weightb=1" -bf 2
# A size not a whole number of macroblocks (cropped), several slices.
ffmpeg -nostdin -loglevel error -y -f lavfi -i testsrc2=size=70x46:rate=25:duration=0.32 -pix_fmt yuv420p -c:v libx264 -profile:v main -slices 3 -bf 1 -an -f h264 crop.264
ffmpeg -nostdin -loglevel error -y -i crop.264 -f framemd5 -pix_fmt yuv420p crop.md5
# Intra only, CABAC, high QP and low: every intra mode.
enc intra $M -pix_fmt yuv420p -c:v libx264 -profile:v high -g 1 -qp 30
# MP4 (avcC, length-prefixed NAL units) for the playback core.
ffmpeg -nostdin -loglevel error -y $S -pix_fmt yuv420p -c:v libx264 -profile:v main -bf 2 -g 6 -an h264.mp4
ffmpeg -nostdin -loglevel error -y -i h264.mp4 -fps_mode passthrough -f framemd5 -pix_fmt yuv420p h264_mp4.md5
