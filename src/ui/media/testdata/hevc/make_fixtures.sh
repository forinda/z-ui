#!/bin/bash
# HEVC fixtures by ffmpeg's libx265, each with ffmpeg's framemd5.
set -e
cd "$(dirname "$0")"
S="-f lavfi -i testsrc2=size=64x48:rate=25:duration=0.24"
M="-f lavfi -i mandelbrot=size=96x64:rate=25:end_pts=10 -t 0.24"
enc() { n=$1; shift; ffmpeg -nostdin -loglevel error -y "$@" -an -f hevc "$n.265"; ffmpeg -nostdin -loglevel error -y -i "$n.265" -fps_mode passthrough -f framemd5 -pix_fmt "${OUT:-yuv420p}" "$n.md5"; }
enc intra $M -pix_fmt yuv420p -c:v libx265 -x265-params "keyint=1:log-level=0"
enc intra_odd -f lavfi -i testsrc2=size=70x46:rate=25:duration=0.12 -pix_fmt yuv420p -c:v libx265 -x265-params "keyint=1:log-level=0"
enc intra_sl $M -pix_fmt yuv420p -c:v libx265 -x265-params "keyint=1:log-level=0:scaling-list=default:tskip=1:no-sao=1"
enc inter $S -pix_fmt yuv420p -c:v libx265 -x265-params "log-level=0:bframes=3:ref=3:keyint=12"
enc inter_m $M -pix_fmt yuv420p -c:v libx265 -x265-params "log-level=0:bframes=2:ref=4:weightp=1:weightb=1:amp=1:rect=1:keyint=8"
OUT=yuv420p10le enc main10 $M -pix_fmt yuv420p10le -c:v libx265 -x265-params "log-level=0:bframes=2:keyint=6"
ffmpeg -nostdin -loglevel error -y -f lavfi -i testsrc2=size=64x48:rate=25:duration=0.4 -pix_fmt yuv420p -c:v libx265 -tag:v hvc1 -x265-params "log-level=0:bframes=2:keyint=6" -an hevc.mp4
ffmpeg -nostdin -loglevel error -y -i hevc.mp4 -fps_mode passthrough -f framemd5 -pix_fmt yuv420p hevc_mp4.md5
