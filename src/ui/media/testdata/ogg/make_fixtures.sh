#!/bin/sh
# Ogg fixtures (#990), made by ffmpeg 8 with libopus, libvorbis, flac and libtheora; packets.txt is ffprobe's
# listing of each (stream, pts, duration, size, flags) that ogg.zig's tests read back.
set -e
f() { ffmpeg -hide_banner -loglevel error -y -bitexact "$@"; }
f -f lavfi -i sine=frequency=440:duration=1 -c:a libopus -b:a 24k -ac 1 opus.opus
f -f lavfi -i sine=frequency=330:duration=0.25 -c:a libopus -b:a 24k -ac 2 opus_short.opus
f -f lavfi -i sine=frequency=440:duration=0.5:sample_rate=22050 -c:a libvorbis -q:a 0 -ac 2 vorbis.ogg
f -f lavfi -i sine=frequency=440:duration=0.25:sample_rate=8000 -c:a flac -f ogg flac.ogg
f -f lavfi -i testsrc=size=64x48:rate=10:duration=0.5 -f lavfi -i sine=duration=0.5:sample_rate=22050 \
  -c:v libtheora -q:v 4 -c:a libvorbis -q:a 0 -ac 1 -shortest theora_vorbis.ogg
cat opus.opus opus_short.opus > chained.opus
: > packets.txt
for x in opus.opus opus_short.opus vorbis.ogg flac.ogg theora_vorbis.ogg; do
  echo "# $x" >> packets.txt
  ffprobe -hide_banner -loglevel error -show_entries packet=stream_index,pts,duration,size,flags -of csv=p=0 "$x" >> packets.txt
done
