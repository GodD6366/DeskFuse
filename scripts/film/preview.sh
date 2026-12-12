#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

source_video=artifacts/film/silent.mp4
prefix=$1
cwebp -quiet -resize 960 540 -q 83 "$2" -o "$prefix.webp"
for width in 960 640; do
  if [[ $width == 960 ]]; then
    fps=24; crf=26; peak=640k
  else
    fps=20; crf=27; peak=340k
  fi
  ffmpeg -v error -y -i "$source_video" -an -vf "fps=$fps,scale=$width:-2:flags=lanczos" \
    -c:v libx264 -preset slow -crf "$crf" -maxrate "$peak" -bufsize "$peak" -g "$((fps*2))" \
    -pix_fmt yuv420p -movflags +faststart "$prefix-$width.mp4"
done
ls -lh "$prefix"*
