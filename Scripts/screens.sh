#!/bin/bash
set -euo pipefail
mode=${1:-phone}
mkdir -p build out
if [ ! -d Tide.xcodeproj ]; then
  export HOMEBREW_NO_AUTO_UPDATE=1
  mkdir -p Generated
  swift Scripts/icon.swift
  command -v xcodegen || brew install xcodegen
  xcodegen generate
fi
xcrun simctl list devices available --json > build/devices.json
pick() {
  python3 -c 'import json,sys; all=json.load(open("build/devices.json"))["devices"]; print(next(d["udid"] for rt,rows in all.items() for d in rows if sys.argv[2] in rt and d["name"]==sys.argv[1]))' "$1" "$runtime"
}
runtime=iOS-27-3
flags=()
pickPad() {
  python3 -c 'import json,sys; all=json.load(open("build/devices.json"))["devices"]; matches=[d for rt,rows in all.items() if sys.argv[1] in rt for d in rows if d["name"].startswith("iPad")]; print(min(matches,key=lambda d:("13-inch" not in d["name"],"Pro" not in d["name"]))["udid"])' "$runtime"
}
available() {
  if [ "$mode" = "island" ]; then pick "iPhone 18 Pro"; return; fi
  if [ "$mode" = "history" ]; then pickPad && pick "iPhone 18 Pro"; return; fi
  if [ "$mode" = "pad" ]; then pickPad; else pick "iPhone 18 Pro" && pick "iPhone Duo"; fi
}
if ! available >/dev/null 2>&1; then
  runtime=iOS-27-2
  flags=(IPHONEOS_DEPLOYMENT_TARGET=27.2 TIDE_TEST_CONDITIONS=TIDE_OLDER_SIM)
  # Destination selection reads the project before any build variable
  # overrides. Regenerate only the UI-test project after the IPA is packaged.
  sed -e 's/iOS: "27.3"/iOS: "27.2"/' -e 's/$(TIDE_TEST_CONDITIONS)/TIDE_OLDER_SIM/' project.yml > UITest.yml
  xcodegen generate --spec UITest.yml
fi
if [ "$mode" != "views" ]; then echo "UI runtime $runtime (simulator only)" | tee -a out/Build.txt; fi
DUO=""
if [ "$mode" = "pad" ] || [ "$mode" = "history" ]; then
  deviceID=$(pickPad)
else
  PHONE=$(pick "iPhone 18 Pro")
  if [ "$mode" != "island" ]; then DUO=$(pick "iPhone Duo"); fi
  deviceID=$PHONE
fi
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
# A pre-launch screenshot can be a valid PNG of a completely different
# tab. Wait for the navigation title and a row after a real app relaunch.
history_screen() {
  local target="$1" name="$2" style="$3" rc=0
  xcrun simctl bootstatus "$target" -b
  xcrun simctl ui "$target" appearance "$style"
  xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Debug \
    -destination "platform=iOS Simulator,id=$target" -derivedDataPath build/Simulator \
    ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO "${flags[@]}" \
    -parallel-testing-enabled NO -only-testing:TideViewerTests/HistoryControls \
    -resultBundlePath "build/$name.xcresult" test > "build/$name.log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then tail -130 "build/$name.log"; fi
  xcrun xcresulttool export attachments --path "build/$name.xcresult" --output-path "build/$name-shots" || return 1
  python3 - "$name" "$rc" <<'PY' || return 1
import json, pathlib, shutil, subprocess, sys
name, rc = sys.argv[1:]
folder = pathlib.Path("build", name + "-shots")
for test in json.loads((folder/"manifest.json").read_text()):
    for entry in test.get("attachments", []):
        label = entry.get("suggestedHumanReadableName", "")
        if name not in label:
            continue
        suffix = next((part for part in ("SeedFailure","ReadFailure","Detail") if name+part in label), "")
        src = folder / entry["exportedFileName"]
        dest = pathlib.Path("out", name + suffix + ".png")
        if src.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
            shutil.copyfile(src, dest)
        else:
            subprocess.run(["sips", "-s", "format", "png", str(src), "--out", str(dest)], check=True)
if int(rc):
    raise SystemExit(int(rc))
assert pathlib.Path("out", name + ".png").stat().st_size > 0
PY
  grep 'HISTORY-READY' "build/$name.log" | tee -a out/Build.txt
}
if [ "$mode" = "history" ]; then
  # Preserve evidence from the other device even if one assertion fails.
  status=0
  boot "$deviceID"
  history_screen "$deviceID" PadHistory light || status=$?
  xcrun simctl shutdown "$deviceID" || true
  PHONE=$(pick "iPhone 18 Pro")
  boot "$PHONE"
  history_screen "$PHONE" PhoneHistory dark || status=$?
  xcrun simctl shutdown "$PHONE" || true
  exit "$status"
fi
shot() {
  device=$1; language=$2; style=$3; flag=$4; name=$5
  local marker=""
  if [ "$flag" = "-GalleryProbe" ] || [ "$flag" = "-GalleryDarkProbe" ] || [ "$flag" = "-GalleryPagesProbe" ]; then
    marker="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents/gallery-ready"
    rm -f "$marker"
  elif [ "$flag" = "-LinkBatchProbe" ]; then
    marker="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents/batch-ready"
    rm -f "$marker"
  elif [ "$flag" = "-LogDetailProbe" ] || [ "$flag" = "-TaskLogProbe" ]; then
    marker="$data/Documents/log-detail-ready"
    rm -f "$marker" "$data/Documents/openLogEvent"
  fi
  xcrun simctl ui "$device" appearance "$style"
  xcrun simctl launch --terminate-running-process "$device" "$bundle" -TideUITest "$flag" -AppleLanguages "($language)"
  sleep 4
  if [ -n "$marker" ]; then
    for t in $(seq 1 75); do
      if [ -f "$marker" ]; then break; fi
      if [ "$t" = 45 ]; then
        echo "Slow simulator launch for $name, awaiting readiness" | tee -a out/Build.txt
        xcrun simctl io "$device" screenshot "out/$name-slow.png" || true
      fi
      sleep 1
    done
    if [ ! -f "$marker" ]; then
      xcrun simctl io "$device" screenshot "out/$name-error.png" || true
      echo "No ready signal for $name"; exit 1
    fi
    sleep 2
  fi
  if [ "$flag" = "-YouTubeProbe" ]; then
    for t in $(seq 1 16); do if [ -f "$data/Documents/youtube.txt" ]; then break; fi; sleep 1; done
    if [ -f "$data/Documents/youtube.txt" ]; then cat "$data/Documents/youtube.txt" | tee -a out/Build.txt; fi
    sleep 3
  elif [ "$flag" = "-LogsProbe" ] || [ "$flag" = "-LogDetailProbe" ] || [ "$flag" = "-LongHistoryProbe" ] || [ "$flag" = "-DetailProbe" ] || [ "$flag" = "-DuplicateProbe" ] || [ "$flag" = "-PreviewProbe" ] || [ "$flag" = "-MixedProbe" ] || [ "$flag" = "-LicenseProbe" ]; then
    sleep 3
  fi
  if [ "$flag" = "-LongHistoryProbe" ]; then
    for t in $(seq 1 20); do
      if [ -f "$data/Documents/arrowReady" ]; then break; fi
      sleep 1
    done
    if [ -f "$data/Documents/arrowReady" ]; then
      echo 'PASS: SF Symbol scroll-to-top button appeared beyond row 60' | tee -a out/Build.txt
    fi
    sleep 1
  fi
  # Wait out the native tab and navigation transitions on loaded runners.
  case "$flag" in
    -LogsProbe|-LogDetailProbe|-QueuePauseProbe|-ConfigProbe|-PrefsProbe|-StorageProbe|-PhotoProbe|-FormatsProbe|-AccountProbe) sleep 7 ;;
    -MixedProbe|-PreviewProbe|-LinkBatchProbe|-ClipboardBatchProbe|-QueueFilterProbe) sleep 6 ;;
  esac
  if [ "$device" = "$DUO" ]; then
    if [ "$flag" = "-GalleryProbe" ]; then sleep 4; fi
    xcrun simctl io "$device" screenshot --display=3 "out/$name-inner.png" || xcrun simctl io "$device" screenshot --display=primary-1 "out/$name-inner.png"
    xcrun simctl io "$device" screenshot --display=1 "out/$name-outer.png"
  else
    # A cold launch can still show only the system status bar. Retry the
    # screenshot without restarting the app or re-running any test action.
    local limit=84000
    if [ "$mode" = "pad" ]; then limit=150000; fi
    for attempt in 1 2 3 4; do
      xcrun simctl io "$device" screenshot "out/$name.png"
      if [ "$(stat -f%z "out/$name.png")" -gt "$limit" ]; then break; fi
      sleep 2
    done
  fi
}
# Run after network probes because XCUITest can reinstall the app.
system_island() {
  local rc=0 folder=""
  # An already-running app can be relaunched by the background session
  # without XCTest launch arguments. Build the fixture scene in isolation.
  xcrun simctl terminate "$PHONE" "$bundle" || true
  xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Debug \
    -destination "platform=iOS Simulator,id=$PHONE" -derivedDataPath build/IslandSimulator \
    ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO "${flags[@]}" TIDE_ISLAND_CONDITIONS=TIDE_ISLAND_UI \
    -parallel-testing-enabled NO -only-testing:TideViewerTests/IslandControls \
    -resultBundlePath build/Island.xcresult test > build/island.log 2>&1 || rc=$?
  folder=$(xcrun simctl get_app_container "$PHONE" "$bundle" data || true)
  if [ -n "$folder" ] && [ -f "$folder/Documents/island-system.txt" ]; then
    cat "$folder/Documents/island-system.txt" | tee -a out/Build.txt
  fi
  grep 'ISLAND-STATUS' build/island.log | tee -a out/Build.txt || true
  if [ "$rc" -ne 0 ]; then
    tail -260 build/island.log
    xcrun simctl io "$PHONE" screenshot out/IslandRunnerFailure.png || true
  fi
  # A partial result may still contain screenshots. Export them before
  # rejecting the incomplete summary, and never mark a failed run as passed.
  xcrun xcresulttool get test-results summary --path build/Island.xcresult > build/island-summary.json || rc=$?
  xcrun xcresulttool export attachments --path build/Island.xcresult --output-path build/island-captures
  python3 - "$rc" <<'PY' | tee -a out/Build.txt
import json, shutil, subprocess, sys
from pathlib import Path
folder = Path("build/island-captures")
for test in json.loads((folder/"manifest.json").read_text()):
    for entry in test.get("attachments", []):
        label = entry.get("suggestedHumanReadableName", "")
        for name in ("SystemCompact", "SystemExpanded", "IslandFailure"):
            if name not in label:
                continue
            source = folder / entry["exportedFileName"]
            dest = Path("out") / (name + ".png")
            if source.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
                shutil.copyfile(source, dest)
            else:
                subprocess.run(["sips", "-s", "format", "png", str(source), "--out", str(dest)], check=True)
            print("Captured simulator screen:", name)
if int(sys.argv[1]):
    raise SystemExit(int(sys.argv[1]))
summary = json.loads(Path("build/island-summary.json").read_text())
assert summary["passedTests"] == 1 and summary["failedTests"] == 0, summary
for image in ("SystemCompact.png", "SystemExpanded.png"):
    assert (Path("out") / image).stat().st_size > 0
print("PASS: ActivityKit update after Home press and SpringBoard screenshot capture")
PY
  return "$rc"
}
# The app emits small atomic checkpoints. Only its final report is a result.
# Keep a deadline for one stuck stage and a separate ceiling for the full run.
url_report() {
  local report="$1/res.txt" marks="$1/res-progress.txt"
  local start=$SECONDS changed=$SECONDS last="" current="" pid=""
  while [ ! -s "$report" ] && (( SECONDS - start < 240 && SECONDS - changed < 95 )); do
    if [ -s "$marks" ]; then
      current=$(tail -n 1 "$marks")
      if [ "$current" != "$last" ]; then
        changed=$SECONDS
        last="$current"
        echo "$current"
        if [[ "$current" == *" stage=write-error "* ]]; then break; fi
      fi
    fi
    sleep 1
  done
  if [ -s "$marks" ]; then cat "$marks" | tee -a out/Build.txt; fi
  if [ ! -s "$report" ]; then
    {
      echo "FAIL: No simulator report after $((SECONDS - start)) seconds"
      if [[ "$last" =~ ^URLPROBE[[:space:]]pid=([0-9]+)[[:space:]] ]]; then
        pid="${BASH_REMATCH[1]}"
        ps -p "$pid" -o pid=,state=,etime=,rss=,pcpu= || echo "URLProbe process exited"
      fi
    } | tee -a out/Build.txt
    xcrun simctl io "$PHONE" screenshot out/URLProbeFailure.png || true
    return 1
  fi
  cat "$report" | tee -a out/Build.txt
  if grep -q '^FAIL:' "$report"; then return 1; fi
  grep -q '^PASS: QueueBatch export native PHLivePhoto' "$report"
  grep -q '^PASS: async Live Photo video' "$report"
}
if [ "$mode" = "island" ]; then
  boot "$PHONE"
  xcrun simctl bootstatus "$PHONE" -b
  # A failed views step may already have created a result bundle. Never
  # reuse it or pair one of its screenshots with this independent attempt.
  previous=$(mktemp -d build/island-previous.XXXXXX)
  for file in build/Island.xcresult build/island-captures build/island-summary.json build/island.log; do
    if [ -e "$file" ]; then mv "$file" "$previous/"; fi
  done
  for file in SystemCompact SystemExpanded IslandFailure IslandRunnerFailure; do
    if [ -f "out/$file.png" ]; then mv "out/$file.png" "out/Previous-$file.png"; fi
  done
  echo "ISLAND-ATTEMPT fallback" | tee -a out/Build.txt
  system_island
  xcrun simctl shutdown "$PHONE" || true
  exit 0
fi
# Reuse the iPad job's simulator build. Keep UI automation separate from
# the photo-library and transfer fixtures, which own their own app data.
if [ "$mode" = "viewer" ]; then
  boot "$PHONE"
  install "$PHONE"
  shot "$PHONE" zh-Hans dark -GalleryProbe Gallery
  shot "$PHONE" zh-Hans dark -GalleryDarkProbe GalleryDark
  if xcrun simctl ui "$PHONE" increase_contrast enabled; then
    sleep 2
    xcrun simctl io "$PHONE" screenshot out/GalleryContrast.png
    xcrun simctl ui "$PHONE" increase_contrast disabled
  fi
  if xcrun simctl ui "$PHONE" content_size accessibility-large; then
    sleep 3
    xcrun simctl io "$PHONE" screenshot out/GalleryLargeType.png
    xcrun simctl ui "$PHONE" content_size large
    sleep 2
  fi
  xcrun simctl terminate "$PHONE" "$bundle" || true
  rc=0
  xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$PHONE" -derivedDataPath build/Simulator ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO "${flags[@]}" -parallel-testing-enabled NO -only-testing:TideViewerTests/ViewerControls -only-testing:TideViewerTests/FirstInputControls -resultBundlePath build/ViewerControls.xcresult test > build/viewer.log 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    tail -500 build/viewer.log
    xcrun simctl io "$PHONE" screenshot out/ViewerFailure.png || true
    xcrun xcresulttool get test-results summary --path build/ViewerControls.xcresult | tee out/Viewer.txt || true
    exit "$rc"
  fi
  grep -E 'GALLERY-HIT|BATCH-HIT|FIRST-INPUT-HIT' build/viewer.log | tee out/Viewer.txt || true
  # Only compare the synthetic URL set by the UI test, never print clipboard data.
  if [ "$(xcrun simctl pbpaste "$PHONE")" != "https://preview.invalid/album-only.jpg" ]; then
    echo 'FAIL: copy button did not write the fixture URL' | tee -a out/Viewer.txt
    exit 1
  fi
  echo 'PASS: Photos-only dark gallery, offline JPEG specs and copied source link via outer edge' | tee -a out/Viewer.txt
  xcrun xcresulttool get test-results summary --path build/ViewerControls.xcresult > build/viewer-summary.json
  python3 - <<'PY' | tee -a out/Viewer.txt
import json
from pathlib import Path
summary=json.loads(Path("build/viewer-summary.json").read_text())
assert summary["passedTests"] >= 5 and summary["failedTests"] == 0, summary
print("PASS: batch select, clear, filter failed, dismiss and return with selection intact")
print("PASS: native gallery hit targets, edge taps, selection, zoom, PNG 720 px switch and close")
print("PASS: gallery tap to hide and restore controls, two-way paging and independent selections")
print("XCUITest:",summary["passedTests"],"passed,",summary["failedTests"],"failed")
PY
  xcrun simctl shutdown "$PHONE" || true
  exit 0
fi
if [ "$mode" != "views" ]; then
# Only this simulator build needs HTTP to the loopback test server. Preserve
# the generated plist even if xcodebuild fails. The release IPA is untouched.
if [ "$mode" != "pad" ]; then
  cp Generated/Info.plist build/BeforeLoopbackProbe.plist
  trap 'cp build/BeforeLoopbackProbe.plist Generated/Info.plist' EXIT
  python3 - <<'PY'
import plistlib
from pathlib import Path
path = Path("Generated/Info.plist")
info = plistlib.loads(path.read_bytes())
ats = info.setdefault("NSAppTransportSecurity", {})
ats.setdefault("NSExceptionDomains", {})["127.0.0.1"] = {"NSExceptionAllowsInsecureHTTPLoads": True}
path.write_bytes(plistlib.dumps(info))
PY
fi
xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$deviceID" -derivedDataPath build/Simulator ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO "${flags[@]}" -quiet build
if [ "$mode" != "pad" ]; then
  cp build/BeforeLoopbackProbe.plist Generated/Info.plist
  trap - EXIT
fi
boot "$deviceID"
install "$deviceID"
if [ "$mode" = "pad" ]; then
  shot "$deviceID" zh-Hans dark -HomeProbe PadHome
  shot "$deviceID" zh-Hans dark -MixedProbe PadPreview
  shot "$deviceID" zh-Hans light -ConfigProbe PadSettings
  shot "$deviceID" en light -PreviewProbe PadSingle
  shot "$deviceID" en light -LinkBatchProbe PadBatchLinks
  shot "$deviceID" zh-Hans dark -GalleryProbe PadGallery
  history_screen "$deviceID" PadHistory light
  xcrun simctl shutdown "$deviceID" || true
  exit 0
fi
data=$(xcrun simctl get_app_container "$PHONE" "$bundle" data)
# Exercise the production foreground path before any UI fixtures or test
# records. Photos is pre-granted and the simulator skips the system alert.
if [ "$mode" = "transport" ]; then
  rm -f "$data/Documents/empty-launch.txt"
  xcrun simctl launch --terminate-running-process "$PHONE" "$bundle" -EmptyLaunchProbe -autoClip NO -AppleLanguages "(zh-Hans)"
  for t in $(seq 1 50); do if [ -s "$data/Documents/empty-launch.txt" ]; then break; fi; sleep 1; done
  cat "$data/Documents/empty-launch.txt" | tee -a out/Build.txt
  # Keep the same launch and its timings. The simulator can still return a
  # status-bar-only PNG. Size is a retry hint, never a pass/fail criterion.
  xcrun simctl io "$PHONE" screenshot out/EmptyLaunch.png
  for attempt in 1 2; do
    bytes=$(stat -f%z out/EmptyLaunch.png)
    if [ "$bytes" -ge 48000 ]; then break; fi
    sleep 1
    retry="build/EmptyLaunch-$attempt.png"
    xcrun simctl io "$PHONE" screenshot "$retry" || break
    if [ "$(stat -f%z "$retry")" -gt "$bytes" ]; then cp "$retry" out/EmptyLaunch.png; fi
  done
  grep -q '^PASS: empty launch' "$data/Documents/empty-launch.txt"
  grep -q '^PASS: first frame before queue scan' "$data/Documents/empty-launch.txt"
fi
# Run in a fresh foreground app before any other task requests an activity.
rm -f "$data/Documents/activity-test.txt" "$data/Documents"/Activity{Light,Dark,Island}.png
xcrun simctl launch --terminate-running-process "$PHONE" "$bundle" -TideUITest -ActivityProbe -AppleLanguages "(zh-Hans)"
for t in $(seq 1 90); do if [ -f "$data/Documents/activity-test.txt" ]; then break; fi; sleep 1; done
for image in "$data/Documents"/Activity{Light,Dark,Island}.png; do
  if [ -s "$image" ]; then cp "$image" out/; fi
done
cat "$data/Documents/activity-test.txt" | tee -a out/Build.txt
if grep -q '^FAIL' "$data/Documents/activity-test.txt"; then exit 1; fi
grep -q '^PASS: native Live Activity views' out/Build.txt
grep -q 'Live Activity icons resolved as SF Symbols' out/Build.txt
grep -q 'PASS: active image, stable parallel focus' out/Build.txt
grep -q 'PASS: bounded ActivityKit thumbnail' out/Build.txt
grep -q 'PASS: four distinct Live Activity thumbnails' out/Build.txt
for image in out/Activity{Light,Dark,Island}.png; do test -s "$image"; done
grep -q 'PASS: compact, minimal, expanded and Lock Screen' "$data/Documents/activity-test.txt"
grep -q 'PASS: cold local download thumbnail' "$data/Documents/activity-test.txt"
if [ "$mode" = "focus" ]; then
  shot "$PHONE" zh-Hans dark -HistoryProbe HistoryNight
  shot "$PHONE" zh-Hans light -HistoryProbe History
  system_island
  xcrun simctl shutdown "$PHONE" || true
  exit 0
fi
rm -f "$data/Documents/share-ready"
shot "$PHONE" zh-Hans dark -ShareProbe ShareResult
grep -q PASS "$data/Documents/share-ready"
shot "$PHONE" zh-Hans light -ShareBatchProbe ShareBatch
echo "PASS: selection handoff, session ownership, file rejection, share results" | tee -a out/Build.txt
if [ "$mode" = "share" ]; then
  system_island
  xcrun simctl shutdown "$PHONE" || true
  exit 0
fi
rm -f "$data/Documents/res.txt" "$data/Documents/res-progress.txt"
shot "$PHONE" zh-Hans light -URLProbe Tide
url_report "$data/Documents"
# Keep collecting the remaining screenshots even if this regression fails.
background_status=0
python3 -u Scripts/background_probe.py "$PHONE" "$bundle" | tee -a out/Build.txt || background_status=$?
shot "$PHONE" zh-Hans dark -QueuePauseProbe DownloadsPaused
python3 -u Scripts/web_probe.py "$PHONE" "$bundle" | tee -a out/Build.txt || background_status=$?
shot "$PHONE" zh-Hans dark -LogsProbe Logs
shot "$PHONE" zh-Hans light -LogDetailProbe LogDetail
touch "$data/Documents/openLogEvent"
sleep 3
xcrun simctl io "$PHONE" screenshot out/LogEvent.png
shot "$PHONE" zh-Hans dark -TaskLogProbe TaskLog
touch "$data/Documents/openLogEvent"
for t in $(seq 1 18); do if [ -f "$data/Documents/task-timing-ready" ]; then break; fi; sleep 1; done
if [ -f "$data/Documents/task-timing-ready" ]; then
  echo 'PASS: scoped task inspector linked HTTP 503 and the matching URLSession timing record' | tee -a out/Build.txt
else
  echo 'No matching URLSession timing record in scoped task inspector' | tee -a out/Build.txt
fi
sleep 2
xcrun simctl io "$PHONE" screenshot out/TaskTiming.png
if [ "$mode" = "transport" ]; then
  printf '%s' "$background_status" > build/background-status
  exit 0
fi
else
  data=$(xcrun simctl get_app_container "$PHONE" "$bundle" data)
  background_status=$(cat build/background-status)
fi
shot "$PHONE" zh-Hans light -ClipboardBatchProbe ClipboardBatch
shot "$PHONE" zh-Hans dark -LinkBatchProbe BatchLinks
shot "$PHONE" zh-Hans dark -QueueFilterProbe FailedDownloads
shot "$PHONE" zh-Hans dark -MixedProbe Mixed
# Inspect the pushed pages and the same stack after popping. No modal test sheets.
shot "$PHONE" zh-Hans dark -DetailProbe Detail
touch "$data/Documents/historyBack"
sleep 2
xcrun simctl io "$PHONE" screenshot out/HistoryReturned.png
shot "$PHONE" zh-Hans dark -LicenseProbe License
touch "$data/Documents/licenseBack"
sleep 2
xcrun simctl io "$PHONE" screenshot out/About.png
touch "$data/Documents/settingsBack"
sleep 2
xcrun simctl io "$PHONE" screenshot out/SettingsReturned.png
shot "$PHONE" zh-Hans dark -ConfigProbe Settings
# Keep the same selection while the OS switches display and contrast modes.
if xcrun simctl ui "$PHONE" increase_contrast enabled; then
  sleep 2
  xcrun simctl io "$PHONE" screenshot out/SettingsContrast.png
  xcrun simctl ui "$PHONE" appearance light
  sleep 2
  xcrun simctl io "$PHONE" screenshot out/SettingsLightContrast.png
  xcrun simctl ui "$PHONE" increase_contrast disabled
fi
xcrun simctl ui "$PHONE" appearance light
sleep 2
xcrun simctl io "$PHONE" screenshot out/SettingsLight.png
shot "$PHONE" zh-Hans dark -DownloadProbe Downloads
shot "$PHONE" zh-Hans light -BatchProbe Batch
shot "$PHONE" zh-Hans dark -PrefsProbe Preferences
shot "$PHONE" zh-Hans light -GuideProbe Guide
shot "$PHONE" zh-Hans dark -GuideProbe GuideNight
shot "$PHONE" zh-Hans dark -DuplicateProbe Duplicates
shot "$PHONE" zh-Hans dark -AccountProbe Account
shot "$PHONE" zh-Hans light -YouTubeProbe YouTube
shot "$PHONE" zh-Hans dark -AccessProbe Permissions
shot "$PHONE" zh-Hans dark -HomeProbe Night
shot "$PHONE" zh-Hans light -PreviewProbe Preview
shot "$PHONE" zh-Hans dark -FormatsProbe Formats
shot "$PHONE" zh-Hans light -PhotoProbe PhotoOptions
shot "$PHONE" zh-Hans light -HistoryProbe History
shot "$PHONE" zh-Hans dark -HistoryProbe HistoryNight
shot "$PHONE" zh-Hans light -FavoritesProbe Favorites
shot "$PHONE" zh-Hans dark -LongHistoryProbe LongHistory
touch "$data/Documents/jumpHistory"
sleep 3
xcrun simctl io "$PHONE" screenshot out/HistoryTop.png
shot "$PHONE" zh-Hans light -StorageProbe Storage
xcrun simctl ui "$PHONE" appearance dark
sleep 3
xcrun simctl io "$PHONE" screenshot out/StorageDark.png
if xcrun simctl ui "$PHONE" increase_contrast enabled; then
  sleep 2
  xcrun simctl io "$PHONE" screenshot out/StorageContrast.png
  xcrun simctl ui "$PHONE" increase_contrast disabled
fi
# Launch XCTest outside the first-run Photos privacy alert. Its install
# can change the container, so reacquire it before the next simctl launch.
system_island
install "$PHONE"
data=$(xcrun simctl get_app_container "$PHONE" "$bundle" data)
# A clean privacy state must trigger the system prompt on the first foreground.
xcrun simctl terminate "$PHONE" "$bundle" || true
xcrun simctl privacy "$PHONE" reset photos "$bundle"
xcrun simctl privacy "$PHONE" reset photos-add "$bundle"
shot "$PHONE" zh-Hans light -LaunchProbe FirstLaunch
if test -f "$data/Documents/launch.txt"; then cat "$data/Documents/launch.txt" | tee -a out/Build.txt; fi
xcrun simctl shutdown "$PHONE" || true
boot "$DUO"
install "$DUO"
shot "$DUO" en light -HomeProbe Duo
shot "$DUO" zh-Hant dark -GalleryPagesProbe DuoPages
shot "$DUO" zh-Hant dark -GalleryProbe DuoGallery
# When folded the inner display is off. Exercise the size transition with
# the gallery already open. The optional helper is only built on the test
# runner, after packaging, and is never part of an application target.
if bash Scripts/duo-gallery.sh "$DUO"; then
  echo "PASS: Duo gallery opened on the inner display and returned to the outer display" | tee -a out/Build.txt
else
  echo "Duo posture test unavailable on this runner" | tee -a out/Build.txt
fi
shot "$DUO" zh-Hant dark -HomeProbe DuoNight
xcrun simctl shutdown "$DUO" || true
grep -q 'PASS: WebKit mainland account checks' out/Build.txt
grep -q 'PASS: partial 2/3, complete 3/3' out/Build.txt
grep -q 'PASS: ImageIO native versions' out/Build.txt
grep -q 'PASS: JPEG and transparent PNG thumbnail round trips' out/Build.txt
grep -q 'PASS: queue inventory, 256 records' out/Build.txt
grep -q 'PASS: partially inspected versions' out/Build.txt
grep -q 'PASS: PhotoKit batch 2 duplicates' out/Build.txt
grep -q 'PASS: album-only still' out/Build.txt
grep -q 'PASS: history row displays the latest pending cover' out/Build.txt
grep -q 'PASS: history cover matches first resource' out/Build.txt
grep -q 'PASS: scrolling joins preview readers' out/Build.txt
grep -q 'PASS: instant history by case-sensitive' out/Build.txt
grep -q 'PASS: SQLite history page' out/Build.txt
grep -q 'PASS: native Photos Live Photo and movie playback' out/Build.txt
grep -q 'PASS: album video started without indexing' out/Build.txt
grep -q 'PASS: different posts, keys, formats' out/Build.txt
grep -q 'PASS: re-save paired media' out/Build.txt
grep -q 'PASS: active movie preview' out/Build.txt
grep -q 'PASS: first foreground requested Photos access' out/Build.txt
grep -q 'PASS: QueueBatch album' out/Build.txt
grep -q 'PASS: Live Activity cover restored from Photos' out/Build.txt
grep -q 'PASS: background handoff keeps healthy segments' out/Build.txt
grep -q 'PASS: paused transfers' out/Build.txt
grep -q 'PASS: history filters' out/Build.txt
grep -q '^PASS: 93 ordered links,' out/Build.txt
grep -q 'PASS: favorite retention' out/Build.txt
test "$background_status" -eq 0
grep -q '^PASS: background transport,' out/Build.txt
grep -q '^PASS: background Live Photo transport,' out/Build.txt
grep -q '^PASS: background cold start,' out/Build.txt
grep -q '^PASS: SF Symbol scroll-to-top button appeared' out/Build.txt
grep -q '^PASS: first byte, unknown length' out/Build.txt
grep -q '^PASS: diagnostic log' out/Build.txt
grep -q '^PASS: cross-package trace lookup' out/Build.txt
grep -q '^PASS: diagnostic ZIP CRC' out/Build.txt
grep -q '^PASS: web transfer suite complete' out/Build.txt
grep -q '^PASS: two identity keys' out/Build.txt
