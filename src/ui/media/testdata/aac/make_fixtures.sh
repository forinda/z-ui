#!/bin/bash
# SPDX-License-Identifier: MIT
# AAC-LC fixtures for zui's decoder (#992), made by ffmpeg's own AAC encoder from its test sources; each <name>.raw
# is ffmpeg's decode of the file (f32le, channels interleaved, in the stream's order: `-channel_layout` kept as
# coded), the reference zui's decode is compared with. pns.aac has noise substitution on: its noise is random,
# so it's compared by energy, not sample for sample.
set -e
src() { # channels seconds rate
  local in="-f lavfi -i sine=frequency=440:sample_rate=$3:duration=$2 -f lavfi -i anoisesrc=d=$2:c=pink:r=$3:a=0.3:seed=992 -f lavfi -i aevalsrc=if(lt(mod(t\,0.1)\,0.002)\,0.9*sin(2*PI*3000*t)\,0):s=$3:d=$2"
  case $1 in
    1) echo "$in -filter_complex [0][1][2]amix=inputs=3" ;;
    2) echo "$in -filter_complex [1]asplit[n1][n2];[0][n1][2]amix=inputs=3[l];[n2]volume=0.7[r];[l][r]join=inputs=2:channel_layout=stereo" ;;
    6) echo "$in -filter_complex [0][1][2]amix=inputs=3,asplit=6[a][b][c][d][e][f];[b]volume=0.5[b2];[d]volume=0.3[d2];[a][b2][c][d2][e][f]join=inputs=6:channel_layout=5.1" ;;
  esac
}
enc() { # name channels seconds rate ext aac-options...
  local name=$1 ch=$2 sec=$3 rate=$4 ext=$5; shift 5
  ffmpeg -v error -y $(src $ch $sec $rate) -c:a aac "$@" $name.$ext
}
ref() { ffmpeg -v error -y -i $1 -f f32le $2; }
enc stereo 2 0.5 44100 aac -b:a 128k -aac_pns 0
enc stereo 2 0.5 44100 m4a -b:a 128k -aac_pns 0
enc mono8k 1 0.4 8000 aac -b:a 16k -aac_pns 0
enc surround 6 0.15 48000 aac -b:a 256k -aac_pns 0
enc hi96 1 0.1 96000 aac -b:a 96k -aac_pns 0
# White noise at 44.1 kHz, 64 kb/s: the encoder substitutes noise for its bands.
ffmpeg -v error -y -f lavfi -i "anoisesrc=d=0.3:c=white:r=44100:a=0.5:seed=7" -ac 2 -c:a aac -aac_pns 1 -b:a 64k pns.aac
ref stereo.aac stereo.raw
ref mono8k.aac mono8k.raw
ref hi96.aac hi96.raw
# ffmpeg reorders 5.1 to L R C LFE Ls Rs; the stream's order (C L R Ls Rs LFE) asked back, as zui gives it.
ffmpeg -v error -y -i surround.aac -af "channelmap=map=FC|FL|FR|BL|BR|LFE:channel_layout=6.0" -f f32le surround.raw 2>/dev/null || \
  ffmpeg -v error -y -i surround.aac -af "pan=6c|c0=FC|c1=FL|c2=FR|c3=BL|c4=BR|c5=LFE" -f f32le surround.raw
ref pns.aac pns.raw
# Matroska: the ADTS stream remuxed (CodecPrivate the AudioSpecificConfig).
ffmpeg -v error -y -i stereo.aac -c copy stereo.mka
