#!/bin/bash
# FLAC fixtures for zui's decoder (#1095), made by ffmpeg's FLAC encoder from its own test sources. FLAC is
# lossless, so each <name>.raw is the input itself (s16le, channels interleaved), which the decode must equal
# sample for sample, ffmpeg's decode checked to equal it too; for 24 bits ffmpeg's decode (s32le, low byte 0).
set -e
src() { # channels seconds [aformat extra]
  local layout=mono; [ "$1" = 6 ] && layout=5.1
  local in="-f lavfi -i sine=frequency=440:sample_rate=44100:duration=$2 -f lavfi -i anoisesrc=d=$2:c=pink:r=44100:a=0.3:seed=1095 -f lavfi -i sine=frequency=97:sample_rate=44100:duration=$2"
  if [ "$1" = 2 ]; then
    # Left and right apart, so the side channel isn't silence.
    echo "$in -filter_complex [1]asplit[n1][n2];[0][n1]amix=inputs=2[l];[2][n2]amix=inputs=2,volume=0.7[r];[l][r]join=inputs=2:channel_layout=stereo$3"
  else
    echo "$in -filter_complex [0][1][2]amix=inputs=3,aformat=channel_layouts=$layout$3"
  fi
}
enc() { # name channels seconds sample_fmt flac-options...
  local name=$1 ch=$2 sec=$3 fmt=$4 extra=; shift 4
  # wasted: 16-bit samples written as 24, their low 8 bits zero.
  [ "$name" = wasted ] && extra=,aformat=sample_fmts=s16
  ffmpeg -v error -y $(src $ch $sec $extra) -sample_fmt $fmt "$@" -c:a flac $name.flac
  if [ "$fmt" = s32 ]; then
    # 24 bits: the encoder keeps the top 24 of the 32-bit input; the reference is ffmpeg's decode, whose low
    # bytes are checked to be zero.
    ffmpeg -v error -y -i $name.flac -f s32le $name.raw
    python3 -I -c "import sys; d=open(sys.argv[1],'rb').read(); assert all(b == 0 for b in d[0::4])" $name.raw
  else
    ffmpeg -v error -y $(src $ch $sec $extra) -sample_fmt $fmt "$@" -f s16le $name.raw
    ffmpeg -v error -y -i $name.flac -f s16le - | cmp - $name.raw
  fi
}
enc st_auto 2 0.3 s16
enc st_indep 2 0.2 s16 -ch_mode 0
enc st_left_side 2 0.2 s16 -ch_mode 1
enc st_right_side 2 0.2 s16 -ch_mode 2
enc st_mid_side 2 0.2 s16 -ch_mode 3
enc mono_fixed 1 0.2 s16 -lpc_type 1
enc mono_fixed4 1 0.2 s16 -lpc_type 1 -min_prediction_order 4 -max_prediction_order 4
enc mono_levinson 1 0.2 s16 -lpc_type 2 -max_prediction_order 32 -lpc_coeff_precision 15
enc mono_cholesky 1 0.2 s16 -lpc_type 3
enc mono_verbatim 1 0.1 s16 -lpc_type 0
enc mono_rice5 1 0.2 s16 -exact_rice_parameters 1 -compression_level 12
enc st24 2 0.2 s32 -bits_per_raw_sample 24
enc wasted 2 0.1 s32 -bits_per_raw_sample 24
enc surround 6 0.1 s16
# Silence: constant subframes.
ffmpeg -v error -y -f lavfi -i anullsrc=r=44100:cl=stereo -t 0.1 -sample_fmt s16 -c:a flac silence.flac
ffmpeg -v error -y -f lavfi -i anullsrc=r=44100:cl=stereo -t 0.1 -sample_fmt s16 -f s16le silence.raw
# The same frames in Ogg, Matroska and MP4.
ffmpeg -v error -y -i st_auto.flac -c copy st_auto.oga
ffmpeg -v error -y -i st_auto.flac -c copy st_auto.mka
ffmpeg -v error -y -i st_auto.flac -c copy -strict -2 st_auto.mp4
# An Ogg file with a video (Theora) beside FLAC: not a sound (review of #1108).
ffmpeg -v error -y -bitexact -f lavfi -i testsrc=size=64x48:rate=10:duration=0.3 -f lavfi -i sine=duration=0.3:sample_rate=8000 \
  -c:v libtheora -q:v 2 -c:a flac -ac 1 -shortest -f ogg theora_flac.ogg
