#!/bin/sh
# Opus fixtures for zui's decoder (#990), made by ffmpeg's libopus from its own test sources, so nothing here
# comes from elsewhere. Each <name>.opus is an Ogg Opus file; <name>.<rate>.s16 is libopus's decode of its
# packets at <rate> (reference.py: raw signed 16-bit little-endian, channels interleaved, pre-skip kept).
# SILK's output is integer arithmetic, so at SILK's own rate zui's decode matches it sample for sample.
set -e
src() { echo "sine=frequency=$1:sample_rate=48000:duration=$2"; }
enc() { # name seconds bitrate bandwidth-cutoff frame-ms channels application
  ffmpeg -v error -y -f lavfi -i "$(src 440 $2)" -f lavfi -i "anoisesrc=d=$2:c=pink:r=48000:a=0.05" \
    -filter_complex "[0][1]amix=inputs=2,aformat=channel_layouts=$( [ "$6" = 2 ] && echo stereo || echo mono)" \
    -c:a libopus -b:a "$3" -cutoff "$4" -frame_duration "$5" -application "$7" -vbr on "$1.opus"
}
dec() { python3 -I reference.py "$1.opus" "$2" "$1.$2.s16"; }
lost() { python3 -I reference.py "$1.opus" "$2" "$1.lose$3.$2.s16" --lose "$3"; }
enc silk_nb 1 8k 4000 20 1 voip;      dec silk_nb 8000
enc silk_mb 1 10k 6000 20 1 voip;     dec silk_mb 12000
enc silk_wb 1 16k 8000 20 1 voip;     dec silk_wb 16000
enc silk_wb10 1 16k 8000 10 1 voip;   dec silk_wb10 16000
enc silk_wb60 1 16k 8000 60 1 voip;   dec silk_wb60 16000
enc silk_st 1 24k 8000 20 2 voip;     dec silk_st 16000
# Packet loss: every 7th packet concealed (SILK's PLC, its comfort noise and the glue after it).
lost silk_wb 16000 7; lost silk_wb60 16000 3; lost silk_st 16000 5
