#!/bin/bash
set -euo pipefail
xcrun simctl list devices available --json > build/devices.json
pick() {
  python3 -c 'import json,sys; all=json.load(open("build/devices.json"))["devices"]; print(next(d["udid"] for rt,rows in sorted(all.items(),key=lambda kv:"iOS-27-3" not in kv[0]) for d in rows if "iOS-27" in rt and d["name"]==sys.argv[1]))' "$1"
}
PHONE=$(pick "iPhone 18 Pro")
DUO=$(pick "iPhone Duo")
bundle=app.raysec.tide
boot() {
  xcrun simctl boot "$1" || true
}
install() {
  xcrun simctl bootstatus "$1" -b
  xcrun simctl install "$1" build/Simulator/Build/Products/Debug-iphonesimulator/Tide.app
  xcrun simctl privacy "$1" grant photos-add "$bundle" || true
  xcrun simctl privacy "$1" grant photos "$bundle" || true
}
shot() {
  device=$1; language=$2; style=$3; flag=$4; name=$5
  xcrun simctl ui "$device" appearance "$style"
  xcrun simctl launch --terminate-running-process "$device" "$bundle" -TideUITest "$flag" -AppleLanguages "($language)"
  sleep 4
  if [ "$flag" = "-YouTubeProbe" ]; then
    for t in $(seq 1 16); do if [ -f "$data/Documents/safari.txt" ]; then break; fi; sleep 1; done
    if [ -f "$data/Documents/safari.txt" ]; then cat "$data/Documents/safari.txt" | tee -a out/Build.txt; fi
    sleep 3
  elif [ "$flag" = "-DetailProbe" ]; then
    sleep 3
  fi
  if [ "$device" = "$DUO" ]; then
    xcrun simctl io "$device" screenshot --display=3 "out/$name-inner.png" || xcrun simctl io "$device" screenshot --display=primary-1 "out/$name-inner.png"
    xcrun simctl io "$device" screenshot --display=1 "out/$name-outer.png"
  else
    xcrun simctl io "$device" screenshot "out/$name.png"
  fi
}
boot "$PHONE"
xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$PHONE" -derivedDataPath build/Simulator ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -quiet build
install "$PHONE"
shot "$PHONE" zh-Hans light -URLProbe Tide
data=$(xcrun simctl get_app_container "$PHONE" "$bundle" data)
for t in $(seq 1 55); do if [ -f "$data/Documents/res.txt" ]; then break; fi; sleep 1; done
if test -f "$data/Documents/res.txt"; then cat "$data/Documents/res.txt" | tee -a out/Build.txt; else echo "No simulator report" | tee -a out/Build.txt; fi
shot "$PHONE" zh-Hans dark -HomeProbe Night
shot "$PHONE" zh-Hans dark -GalleryProbe Gallery
shot "$PHONE" zh-Hans light -PreviewProbe Preview
shot "$PHONE" zh-Hans dark -FormatsProbe Formats
shot "$PHONE" zh-Hans light -PhotoProbe PhotoOptions
shot "$PHONE" zh-Hans light -HistoryProbe History
shot "$PHONE" zh-Hans dark -HistoryProbe HistoryNight
shot "$PHONE" zh-Hans dark -DownloadProbe Downloads
shot "$PHONE" zh-Hans dark -DetailProbe Detail
shot "$PHONE" zh-Hans light -StorageProbe Storage
shot "$PHONE" zh-Hans dark -ConfigProbe Settings
shot "$PHONE" zh-Hans light -GuideProbe Guide
shot "$PHONE" zh-Hans light -YouTubeProbe YouTube
xcrun simctl shutdown "$PHONE" || true
boot "$DUO"
install "$DUO"
shot "$DUO" en light -HomeProbe Duo
shot "$DUO" zh-Hant dark -GalleryProbe DuoGallery
shot "$DUO" zh-Hant dark -HomeProbe DuoNight
xcrun simctl shutdown "$DUO" || true
grep -q 'PASS: WebKit mainland account checks' out/Build.txt
grep -q 'PASS: partial 2/3, complete 3/3' out/Build.txt
grep -q 'PASS: ImageIO native versions' out/Build.txt
