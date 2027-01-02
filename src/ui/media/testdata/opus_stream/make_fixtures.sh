#!/bin/sh
# SPDX-License-Identifier: MIT
# Streamed Ogg Opus fixtures (#1100), made by ffmpeg 8 with libopus: a long stereo sweep (many pages, to seek in),
# a mono one, and a chained file (stereo, then mono, then stereo again) with a title in each link's OpusTags.
set -e
f() { ffmpeg -hide_banner -loglevel error -y -bitexact "$@"; }
f -f lavfi -i "aevalsrc=sin(2*PI*(200+100*t)*t)|0.5*sin(2*PI*330*t):s=48000:d=12" -c:a libopus -b:a 32k -page_duration 100000 long.opus
f -f lavfi -i "sine=frequency=440:duration=3" -ac 1 -c:a libopus -b:a 24k -metadata title=Mono mono.opus
f -f lavfi -i "sine=frequency=550:duration=1.5" -ac 2 -c:a libopus -b:a 24k -metadata title=First a.opus
f -f lavfi -i "sine=frequency=660:duration=1" -ac 1 -c:a libopus -b:a 24k -metadata title=Second b.opus
cat a.opus b.opus a.opus > chained.opus
rm a.opus b.opus
# A video (Theora) multiplexed beside Opus: its pages passed over.
f -f lavfi -i testsrc=size=64x48:rate=10:duration=1 -f lavfi -i "sine=frequency=440:duration=1" -c:v libtheora -q:v 2 \
  -c:a libopus -b:a 24k -ac 1 -shortest theora_opus.ogg
