#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for svg in resources/mice/*.svg; do
  name="$(basename "$svg" .svg)"
  sips -s format png "$svg" --out "DeskFuseApp/Resources/Mice/$name.png" >/dev/null
done
sips -s format png resources/windows-pc.svg --out DeskFuseApp/Resources/Devices/windows-pc.png >/dev/null
cp DeskFuseApp/Resources/Devices/windows-pc.png native/windows/ui/Assets/Devices/windows-pc.png
