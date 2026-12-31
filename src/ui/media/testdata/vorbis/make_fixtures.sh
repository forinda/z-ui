#!/bin/bash
# Vorbis fixtures for zui's decoder (#991), made by ffmpeg's libvorbis encoder from its own test sources; each
# <name>.raw is ffmpeg's own Vorbis decode of the file (f32le, channels interleaved), the reference zui's decode
# is compared with.
set -e
src() { # channels seconds rate
  local in="-f lavfi -i sine=frequency=440:sample_rate=$3:duration=$2 -f lavfi -i anoisesrc=d=$2:c=pink:r=$3:a=0.3:seed=991 -f lavfi -i sine=frequency=97:sample_rate=$3:duration=$2"
  case $1 in
    1) echo "$in -filter_complex [0][1][2]amix=inputs=3" ;;
    # Left and right apart, so coupling carries both magnitude and angle.
    2) echo "$in -filter_complex [1]asplit[n1][n2];[0][n1]amix=inputs=2[l];[2][n2]amix=inputs=2,volume=0.7[r];[l][r]join=inputs=2:channel_layout=stereo" ;;
    6) echo "$in -filter_complex [0][1][2]amix=inputs=3,asplit=6[a][b][c][d][e][f];[b]volume=0.5[b2];[d]volume=0.3[d2];[a][b2][c][d2][e][f]join=inputs=6:channel_layout=5.1" ;;
  esac
}
enc() { # name channels seconds rate container libvorbis-options...
  local name=$1 ch=$2 sec=$3 rate=$4 ext=$5; shift 5
  ffmpeg -v error -y $(src $ch $sec $rate) -c:a libvorbis "$@" $name.$ext
  ffmpeg -v error -y -c:a vorbis -i $name.$ext -f f32le $name.raw
}
enc stereo 2 0.4 44100 ogg -q:a 4
enc mono 1 0.3 22050 ogg -q:a 2
enc low 2 0.3 22050 ogg -q:a -1
enc high 2 0.2 48000 ogg -q:a 10
enc surround 6 0.15 22050 ogg -q:a 3
# A click track: transients make the encoder switch to short blocks and back.
ffmpeg -v error -y -f lavfi -i "aevalsrc='if(lt(mod(t,0.1),0.002),0.9*sin(2*PI*3000*t),0.02*sin(2*PI*200*t))':s=44100:d=0.4" -c:a libvorbis -q:a 5 clicks.ogg
ffmpeg -v error -y -c:a vorbis -i clicks.ogg -f f32le clicks.raw
enc stereo 2 0.4 44100 webm -q:a 4
