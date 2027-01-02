#!/bin/bash
# Fresh simulator only. No signed device builds, personal devices, existing
# simulators, keychain material, downloads or installation of runtime images.
set -euo pipefail
cd "$(dirname "$0")/../.."
test "$(uname -m)" = arm64
test "$(xcrun --sdk iphonesimulator --show-sdk-version)" = 27.3
work="$PWD/build/unified75"
mkdir "$work"
runtime=com.apple.CoreSimulator.SimRuntime.iOS-27-3
model=com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro
xcrun simctl list runtimes --json > "$work/runtimes.json"
python3 - "$work/runtimes.json" "$runtime" <<'PY'
import json, sys
rows=[v for v in json.load(open(sys.argv[1]))['runtimes'] if v['identifier']==sys.argv[2]]
if len(rows)!=1 or not rows[0].get('isAvailable') or (rows[0].get('version'), rows[0].get('buildversion'))!=('27.3','24C64'):
    sys.exit('Missing exact registered runtime; UI not run. No runtime download or substitution.')
PY
device=$(xcrun simctl create "Tide75-${GITHUB_RUN_ID:?}" "$model" "$runtime")
[[ "$device" =~ ^[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}$ ]] || exit 2
trap 'xcrun simctl shutdown "$device" >/dev/null 2>&1 || :; xcrun simctl delete "$device" >/dev/null' EXIT
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
args=(-project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$device"
      -derivedDataPath "$work/DD" ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -parallel-testing-enabled NO)
xcodebuild "${args[@]}" -quiet build-for-testing
app="$work/DD/Build/Products/Debug-iphonesimulator/Tide.app"
for target in Tide TideShare TideActivity; do
  case "$target" in
    Tide) root="$app"; suffix="";;
    TideShare) root="$app/PlugIns/TideShare.appex"; suffix=".share";;
    TideActivity) root="$app/PlugIns/TideActivity.appex"; suffix=".activity";;
  esac
  test "$(plutil -extract CFBundleIdentifier raw -o - "$root/Info.plist")" = "com.raysec.tide.compat$suffix"
  test "$(plutil -extract CFBundleVersion raw -o - "$root/Info.plist")" = 75
done
xcrun simctl install "$device" "$app"
container=$(xcrun simctl get_app_container "$device" com.raysec.tide.compat data)
python3 -B Scripts/Compat75/ui.py seed "$device" "$container"
xcodebuild "${args[@]}" -quiet -resultBundlePath "$work/Unified.xcresult" -test-iterations 1 \
  -only-testing:TideViewerTests/RecordImportControls/testUnifiedMixedBackupInOrdinaryDownloadsAfterRelaunch test-without-building
python3 -B Scripts/Compat75/ui.py unchanged "$device" "$container"
for op in summary tests; do
  xcrun xcresulttool get test-results "$op" --path "$work/Unified.xcresult" > "$work/$op.json"
done
python3 -B Scripts/Compat75/ui.py audit "$device" "$work/summary.json" "$work/tests.json" > "$work/UI-evidence.json"
