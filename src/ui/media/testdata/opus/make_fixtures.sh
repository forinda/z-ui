#!/bin/sh
# Opus fixtures for zui's decoder (#990), made by ffmpeg's libopus from its own test sources, so nothing here
# comes from elsewhere. Each <name>.opus is an Ogg Opus file; <name>.<rate>.s16 is libopus's decode of its
# packets at <rate> (reference.py: raw signed 16-bit little-endian, channels interleaved, pre-skip kept).
# SILK's output is integer arithmetic, so at SILK's own rate zui's decode matches it sample for sample.
set -e
# RFC 6716's own reference decoder (its Appendix A source built as a shared library, e.g. by zig cc) decodes the
# loss fixtures too: SILK's concealment is the RFC's, sample for sample. Its path before anything is overwritten.
: "${RFC_LIB:?set RFC_LIB to RFC 6716's reference decoder built as a shared library}"
src() { echo "sine=frequency=$1:sample_rate=48000:duration=$2"; }
enc() { # name seconds bitrate bandwidth-cutoff frame-ms channels application
  ffmpeg -v error -y -f lavfi -i "$(src 440 $2)" -f lavfi -i "anoisesrc=d=$2:c=pink:r=48000:a=0.05" \
    -filter_complex "[0][1]amix=inputs=2,aformat=channel_layouts=$( [ "$6" = 2 ] && echo stereo || echo mono)" \
    -c:a libopus -b:a "$3" -cutoff "$4" -frame_duration "$5" -application "$7" -vbr on "$1.opus"
}
dec() { python3 -I reference.py "$1.opus" "$2" "$1.$2.s16"; }
fdec() { python3 -I reference.py "$1.opus" 48000 "$1.48000.f32" --float; }
bursts() { echo "aevalsrc=0.6*sin(2*PI*660*t)*lt(mod(t\,0.25)\,0.03):s=48000:d=$1"; }
cenc() { # CELT (lowdelay: CELT alone) name seconds bitrate cutoff frame-ms channels
  ffmpeg -v error -y -f lavfi -i "$(src 440 $2)" -f lavfi -i "anoisesrc=d=$2:c=pink:r=48000:a=0.05" -f lavfi -i "$(bursts $2)" \
    -filter_complex "[0][1][2]amix=inputs=3,aformat=channel_layouts=$( [ "$6" = 2 ] && echo stereo || echo mono)" \
    -c:a libopus -b:a "$3" -cutoff "$4" -frame_duration "$5" -application lowdelay -vbr on "$1.opus"
}
lost() { python3 -I reference.py "$1.opus" "$2" "$1.lose$3.$2.s16" --lose "$3"; }
rfclost() { python3 -I reference.py "$1.opus" "$2" "$1.lose$3.rfc.$2.s16" --lose "$3" --lib "$RFC_LIB"; }
enc silk_nb 1 8k 4000 20 1 voip;      dec silk_nb 8000
enc silk_mb 1 10k 6000 20 1 voip;     dec silk_mb 12000
enc silk_wb 1 16k 8000 20 1 voip;     dec silk_wb 16000
enc silk_wb10 1 16k 8000 10 1 voip;   dec silk_wb10 16000
enc silk_wb60 1 16k 8000 60 1 voip;   dec silk_wb60 16000
enc silk_st 1 24k 8000 20 2 voip;     dec silk_st 16000
# SILK resampled: the same files at 48 kHz.
for x in silk_nb silk_mb silk_wb silk_wb60 silk_st; do dec $x 48000; done
# Packet loss: every 7th packet concealed (SILK's PLC, its comfort noise and the glue after it).
lost silk_wb 16000 7; lost silk_wb60 16000 3; lost silk_st 16000 5
rfclost silk_wb 16000 7; rfclost silk_wb60 16000 3; rfclost silk_st 16000 5
# CELT: libopus's float decode at 48 kHz (raw f32 little-endian); zui's is within rounding of it.
cenc celt_fb20 0.5 64k 20000 20 1;   fdec celt_fb20
cenc celt_st10 0.5 96k 20000 10 2;   fdec celt_st10
cenc celt_fb5 0.5 48k 20000 5 1;     fdec celt_fb5
cenc celt_st2_5 0.5 128k 20000 2.5 2; fdec celt_st2_5
cenc celt_wb20 0.5 32k 8000 20 1;    fdec celt_wb20
cenc celt_swb20 0.5 24k 12000 20 2;  fdec celt_swb20
# Hybrid (SILK and CELT together), and a stream whose encoder switches from hybrid to CELT (redundancy).
src2() { echo "sine=frequency=${1}:sample_rate=48000:duration=${2}"; }
ffmpeg -v error -y -f lavfi -i "$(src2 440 0.5)" -f lavfi -i "anoisesrc=d=0.5:c=pink:r=48000:a=0.05" -filter_complex "[0][1]amix=inputs=2,aformat=channel_layouts=mono" -c:a libopus -b:a 28k -cutoff 20000 -frame_duration 20 -application voip hyb_fb.opus
ffmpeg -v error -y -f lavfi -i "$(src2 440 0.5)" -f lavfi -i "anoisesrc=d=0.5:c=pink:r=48000:a=0.05" -filter_complex "[0][1]amix=inputs=2,aformat=channel_layouts=stereo" -c:a libopus -b:a 40k -cutoff 12000 -frame_duration 10 -application voip hyb_st.opus
ffmpeg -v error -y -f lavfi -i "anoisesrc=d=0.4:c=pink:r=48000:a=0.3" -f lavfi -i "$(src2 300 0.4)" -filter_complex "[0]volume=0.8[a];[1]volume=0.5[b];[a][b]concat=n=2:v=0:a=1,aformat=channel_layouts=mono,asplit[x][y];[y]areverse[r];[x][r]concat=n=2:v=0:a=1" -c:a libopus -b:a 24k -frame_duration 20 -application audio switch.opus
# Switches the encoder doesn't smooth: packets of the files above spliced (splice.py).
python3 -I splice.py splice_mono.opus 1 4 80 silk_nb.opus hyb_fb.opus celt_fb20.opus silk_mb.opus celt_fb5.opus silk_wb10.opus celt_wb20.opus silk_wb.opus
python3 -I splice.py splice_stereo.opus 2 3 48 silk_st.opus celt_st10.opus hyb_st.opus celt_st2_5.opus silk_wb.opus celt_fb20.opus celt_swb20.opus
for x in hyb_fb hyb_st switch splice_mono splice_stereo; do fdec $x; done
# Files: the stereo SILK stream copied into WebM, Matroska and MP4 (the same packets), and 5.1 in Ogg
# (channel mapping family 1: four streams, two of them coupled).
for c in webm mka mp4; do ffmpeg -v error -y -i silk_st.opus -c copy "file_st.$c"; done
ffmpeg -v error -y -f lavfi -i "anoisesrc=d=0.3:c=pink:r=48000:a=0.2" -filter_complex "[0]aformat=channel_layouts=5.1" -c:a libopus -b:a 96k -mapping_family 1 file_51.opus
fdec file_51
# A stereo SILK stream decoded to one channel: the mid, not the left.
python3 -I reference.py silk_st.opus 48000 silk_st.mono.48000.s16 --channels 1
# Fragmented MP4 (its mvhd duration 0, every sample in moof boxes) of the same packets.
ffmpeg -v error -y -i silk_st.opus -c copy -movflags frag_keyframe+empty_moov file_st_frag.mp4
# Fragmented with its first fragment in the movie: the mvhd duration 300 ms, the stream 1 s.
ffmpeg -v error -y -i silk_st.opus -c copy -movflags frag_keyframe -frag_duration 300000 file_st_frag_short.mp4
