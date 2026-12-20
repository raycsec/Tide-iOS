#!/bin/bash
set -euo pipefail
UDID=$(xcrun simctl list devices available --json | python3 -c 'import json,sys; devices=json.load(sys.stdin)["devices"];print(next(d["udid"] for runtime,rows in devices.items() for d in rows if "iOS-27" in runtime and d["name"]=="iPhone 18 Pro"))')
xcrun simctl boot "$UDID" || true
xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath build/Simulator ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -quiet build
xcrun simctl bootstatus "$UDID" -b
bundle=app.raycsec.tide
xcrun simctl install "$UDID" build/Simulator/Build/Products/Debug-iphonesimulator/Tide.app
xcrun simctl privacy "$UDID" grant photos-add "$bundle" || true
xcrun simctl privacy "$UDID" grant photos "$bundle" || true
xcrun simctl launch "$UDID" "$bundle" -TideUITest
data=$(xcrun simctl get_app_container "$UDID" "$bundle" data)
sleep 4
xcrun simctl io "$UDID" screenshot out/Tide.png
xcrun simctl openurl "$UDID" 'tide://downloads'
sleep 2
xcrun simctl io "$UDID" screenshot out/Downloads.png
xcrun simctl openurl "$UDID" 'tide://download?url=https%3A%2F%2Fraw.githubusercontent.com%2Fgithub%2Fexplore%2Fmain%2Ftopics%2Fswift%2Fswift.png'
sleep 3
xcrun simctl io "$UDID" screenshot out/Preview.png
for t in $(seq 1 25); do if [ -f "$data/Documents/res.txt" ]; then break; fi; sleep 1; done
echo >> out/Build.txt
if test -f "$data/Documents/res.txt"; then
  cat "$data/Documents/res.txt" | tee -a out/Build.txt
else
  echo "Simulator probe did not finish" | tee -a out/Build.txt
fi
xcrun simctl terminate "$UDID" "$bundle" || true
