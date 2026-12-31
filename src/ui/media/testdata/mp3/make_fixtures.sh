#!/bin/bash
# MP3 fixtures for zui's decoder (#1096), made by ffmpeg's libmp3lame and libshine from its own test sources
# (seeded noise, tones, clicks that make the encoder switch to short blocks). Each <name>.raw is ffmpeg's mp3float
# decoder's output (s16le, channels interleaved, its gapless trimming applied): zui's decode is compared to it
# within the tolerance MP3 decoders differ by.
set -e
src() { # rate channels seconds
  local layout=mono; [ "$2" = 2 ] && layout=stereo
  echo "-f lavfi -i sine=frequency=440:sample_rate=$1:duration=$3 -f lavfi -i anoisesrc=d=$3:c=pink:r=$1:a=0.2:seed=1096 -f lavfi -i aevalsrc=if(lt(mod(t\,0.1)\,0.002)\,0.8*sin(6000*t)\,0):s=$1:d=$3 -filter_complex [1]asplit[n1][n2];[0][n1][2]amix=inputs=3[l];[n2][2]amix=inputs=2,volume=0.8[r];[l][r]join=inputs=2:channel_layout=stereo,aformat=channel_layouts=$layout"
}
enc() { # name rate channels encoder options...
  local name=$1 rate=$2 ch=$3 encoder=$4; shift 4
  ffmpeg -v error -y $(src $rate $ch 0.3) -c:a $encoder "$@" $name.mp3
  ffmpeg -v error -y -c:a mp3float -i $name.mp3 -f s16le $name.raw
}
enc cbr128 44100 2 libmp3lame -b:a 128k
enc vbr 44100 2 libmp3lame -q:a 2
enc lr_stereo 48000 2 libmp3lame -b:a 160k -joint_stereo 0
enc mono 32000 1 libmp3lame -b:a 64k
enc mpeg2 22050 2 libmp3lame -b:a 64k
enc mpeg25 8000 1 libmp3lame -b:a 16k
enc noxing 44100 2 libmp3lame -b:a 96k -write_xing 0
enc shine 44100 2 libshine -b:a 128k
enc mono44 44100 1 libmp3lame -b:a 48k -write_xing 0
# Layer II, which zui refuses.
ffmpeg -v error -y -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=0.1" -c:a mp2 -b:a 128k -f mp2 layer2.mp3
