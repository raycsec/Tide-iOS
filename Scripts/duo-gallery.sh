#!/bin/bash
set -euo pipefail
# Simulator-only. Use the audited helper from artemnovichkov/hinge (MIT).
# https://github.com/artemnovichkov/hinge/tree/06cb720276281da7f1aadd3874acb0d0ae5eb2b5
# Check the exact bytes before building. No tool code is linked to Tide.
device=$1
revision=06cb720276281da7f1aadd3874acb0d0ae5eb2b5
digest=623d9ddc8e0668de344cc243455277e89ef20ae526dd55e8eefa677f6ed10fb3
source_file=build/duo-pose.m
curl --fail --silent --show-error --connect-timeout 10 --max-time 25 \
  "https://raw.githubusercontent.com/artemnovichkov/hinge/$revision/skills/hinge/scripts/hinge_helper.m" -o "$source_file"
echo "$digest  $source_file" | shasum -a 256 -c -
binary="$PWD/build/duo-pose"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 \
  -O2 -fobjc-arc "$source_file" -o "$binary" -framework Foundation -framework CoreFoundation \
  -framework CoreMotion -framework IOKit
codesign -s - -f "$binary"
pose() {
  xcrun simctl spawn "$device" "$binary" set "$1" 8
}
trap 'pose 0 || true' EXIT
pose 180
sleep 5
xcrun simctl io "$device" screenshot --display=3 out/DuoGallery-open.png
pose 0
trap - EXIT
sleep 5
xcrun simctl io "$device" screenshot --display=1 out/DuoGallery-returned.png
# Inactive displays produce very small, solid black PNGs.
for image in out/DuoGallery-open.png out/DuoGallery-returned.png; do
  test "$(stat -f%z "$image")" -gt 120000
done
