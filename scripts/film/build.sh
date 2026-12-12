#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=artifacts/film
web=web/public/assets/deskfuse-intro-v3
if [[ ${1:-} != --encode-only ]]; then
  node scripts/film/render.mjs
  python3 scripts/film/score.py
fi
test "$(ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames -of csv=p=0 "$out/silent.mp4" | tr -d ',')" = 3240
ffmpeg -v error -y -i "$out/silent.mp4" -i "$out/score.wav" -c:v copy -c:a aac -b:a 256k \
  -movflags +faststart "$out/DeskFuse-1080p60.mp4"
ffmpeg -v error -y -ss 3.8 -i "$out/silent.mp4" -frames:v 1 -q:v 2 "$web.jpg"
ffmpeg -v error -y -i "$out/silent.mp4" -i "$out/score.wav" -vf fps=30 \
  -c:v libx264 -crf 21 -preset medium -maxrate 4M -bufsize 6M -g 60 \
  -c:a aac -b:a 256k -movflags +faststart "$web.mp4"
test "$(wc -c < "$web.mp4")" -lt 25000000
preview=web/public/assets/deskfuse-hero-v3
scripts/film/preview.sh "$preview" "$web.jpg"
python3 scripts/film/verify.py "$out/DeskFuse-1080p60.mp4" "$web.mp4" "$preview-960.mp4" "$preview-640.mp4"
ls -lh "$out/DeskFuse-1080p60.mp4" "$web".*
