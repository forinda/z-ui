#!/bin/sh
# #983: the MP4 and QuickTime fixtures, made by ffmpeg 8, and ffprobe's packet listings beside them (packets.txt:
# file, stream, pts and dts in µs, keyframe, size), which the tests read back. Run from this folder.
set -e
S="-f lavfi -i testsrc2=size=64x48:rate=10:duration=1"
A="-f lavfi -i sine=frequency=440:duration=1"
B="-fflags +bitexact -map_metadata -1"
# H.264 with B-frames (composition offsets, an edit list) and AAC.
ffmpeg -v error -y $S $A -c:v libx264 -preset fast -g 4 -bf 2 -c:a aac -b:a 32k $B h264_aac.mp4
# Fragmented: an empty moov, then moof and mdat pairs.
ffmpeg -v error -y $S -c:v libx264 -g 4 -bf 2 -movflags frag_keyframe+empty_moov+default_base_moof $B frag.mp4
# Fragments whose track fragment headers give the base offset.
ffmpeg -v error -y $S $A -c:v libx264 -g 4 -bf 2 -c:a aac -b:a 32k -movflags frag_keyframe+empty_moov $B frag_base.mp4
# QuickTime: MPEG-4 Part 2 turned 90°, PCM sound in chunks of more than 1024 samples.
ffmpeg -v error -y -noautorotate -display_rotation 90 $S $A -c:v mpeg4 -g 4 -c:a pcm_s16le -ar 22050 -ac 1 $B rot.mov
# VP9 and Opus; AV1.
ffmpeg -v error -y $S $A -c:v libvpx-vp9 -g 4 -b:v 100k -c:a libopus -b:a 16k $B vp9_opus.mp4
ffmpeg -v error -y $S -c:v libaom-av1 -cpu-used 8 -g 4 $B av1.mp4
# Faststart: the moov before the mdat.
ffmpeg -v error -y -i h264_aac.mp4 -c copy -movflags +faststart $B faststart.mp4
# Each probe checked before its lines are written (a pipe's status is its last command's), the listing
# replaced only once every probe has worked.
L=$(mktemp -d)
: > "$L/packets.txt"
for f in h264_aac.mp4 frag.mp4 frag_base.mp4 rot.mov vp9_opus.mp4 av1.mp4 faststart.mp4; do
  ffprobe -v error -show_entries packet=stream_index,pts_time,dts_time,flags,size -of csv=p=0 "$f" > "$L/probe.csv"
  awk -F, -v f="$f" '{ printf "%s %d %.0f %.0f %d %d\n", f, $1, $2*1000000, $3*1000000, (index($5,"K")?1:0), $4 }' "$L/probe.csv" >> "$L/packets.txt"
done
mv "$L/packets.txt" packets.txt
rm -r "$L"
