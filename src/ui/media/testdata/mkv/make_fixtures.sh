#!/bin/sh
# #984: the Matroska and WebM fixtures, made by ffmpeg 8 (libvpx, libopus), and ffprobe's packet listings beside
# them (packets.txt: track, pts in ms, keyframe, size), which the tests read back. Run from this folder.
set -e
T=$(mktemp -d)
printf '1\n00:00:00,100 --> 00:00:00,500\nHello <i>there</i>\n\n2\n00:00:00,600 --> 00:00:00,900\nSecond line\n' > "$T/s.srt"
printf 'WEBVTT\n\n00:00.100 --> 00:00.500\nHello\n\n00:00.600 --> 00:00.900\nAgain\n' > "$T/s.vtt"
ffmpeg -v error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1 -f lavfi -i sine=frequency=440:duration=1 \
  -c:v libvpx -g 4 -b:v 100k -c:a libopus -b:a 16k -fflags +bitexact -map_metadata -1 vp8_opus.webm
ffmpeg -v error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1 -i "$T/s.srt" \
  -c:v libvpx -g 4 -b:v 100k -c:s srt -fflags +bitexact -map_metadata -1 srt.mkv
ffmpeg -v error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1 -i "$T/s.vtt" \
  -c:v libvpx -g 4 -b:v 100k -c:s webvtt -fflags +bitexact -map_metadata -1 vtt.webm
ffmpeg -v error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1 \
  -c:v libvpx -g 4 -b:v 100k -live 1 -fflags +bitexact -map_metadata -1 live.webm
for f in vp8_opus.webm srt.mkv vtt.webm live.webm; do
  ffprobe -v error -show_entries packet=stream_index,pts_time,flags,size -of csv=p=0 "$f" \
    | awk -F, -v f="$f" '{ printf "%s %d %.0f %d %d\n", f, $1, $2*1000, (index($4,"K")?1:0), $3 }'
done > packets.txt
rm -r "$T"
