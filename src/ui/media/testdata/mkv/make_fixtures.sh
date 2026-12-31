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
# The same cues and video, every packet 5 s later: captions timed from the video's first frame.
ffmpeg -v error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1 -i "$T/s.vtt" -output_ts_offset 5 \
  -c:v libvpx -g 4 -b:v 100k -c:s webvtt -fflags +bitexact -map_metadata -1 vtt_offset.webm
# Review of #1109: the sound's blocks starting half a second after the picture's.
ffmpeg -v error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1 -itsoffset 0.5 -f lavfi -i sine=frequency=440:duration=0.5 \
  -c:v libvpx -g 4 -b:v 100k -c:a libopus -b:a 16k -fflags +bitexact -map_metadata -1 late_sound.webm
# Each probe checked before its lines are written (a pipe's status is its last command's), the listing
# replaced only once every probe has worked.
: > "$T/packets.txt"
for f in vp8_opus.webm srt.mkv vtt.webm live.webm; do
  ffprobe -v error -show_entries packet=stream_index,pts_time,flags,size -of csv=p=0 "$f" > "$T/probe.csv"
  awk -F, -v f="$f" '{ printf "%s %d %.0f %d %d\n", f, $1, $2*1000, (index($4,"K")?1:0), $3 }' "$T/probe.csv" >> "$T/packets.txt"
done
mv "$T/packets.txt" packets.txt
rm -r "$T"
