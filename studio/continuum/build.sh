#!/bin/bash
# Run from repo root. Needs macOS, Chrome, node, python3 + numpy, ffmpeg/ffprobe.
set -euo pipefail
out=artifacts/continuum
mkdir -p "$out"
(cd "$out" && npm install --prefix . --no-audit --no-fund playwright-core@1.66.0)
python3 studio/continuum/score.py
node studio/continuum/render.mjs "$@"
if [[ "${1:-}" == --preview ]]; then exit; fi
ffmpeg -hide_banner -loglevel error -y -framerate 60 -i "$out/frames/%04d.jpg" \
  -i "$out/Continuum.wav" -vf 'scale=in_range=full:out_range=tv:out_color_matrix=bt709,format=yuv420p' \
  -colorspace bt709 -color_primaries bt709 -color_trc bt709 \
  -c:v libx264 -threads 8 -crf 15 -preset fast -c:a aac -b:a 256k -ar 48000 \
  -metadata title='DeskFuse — 多台电脑，一张桌面' -movflags +faststart "$out/DeskFuse.mp4"
ffprobe -v error -show_entries stream=codec_name,width,height,pix_fmt,r_frame_rate,sample_rate,channels,start_time,duration,nb_frames,bit_rate "$out/DeskFuse.mp4"
ffmpeg -loglevel error -y -i "$out/DeskFuse.mp4" -c:v libx264 -threads 8 \
  -preset veryfast -crf 21 -c:a copy -movflags +faststart "$out/DeskFuse-Share.mp4"
python3 studio/continuum/verify.py
python3 studio/continuum/verify.py DeskFuse-Share.mp4
