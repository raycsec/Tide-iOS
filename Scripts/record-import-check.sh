#!/bin/bash
# New simulator, no individual user's Files, no release/credentials/network fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
export HOMEBREW_NO_AUTO_UPDATE=1
mkdir -p build/record-import out/record-import Generated
work="$PWD/build/record-import"
out="$PWD/out/record-import"
swiftc -parse-as-library -swift-version 5 App/RecordImportReader.swift Tests/RecordImportReaderTest.swift -o "$work/reader"
"$work/reader"
swift Scripts/icon.swift
command -v xcodegen >/dev/null || brew install xcodegen
xcrun simctl list devices available --json > "$work/devices.json"
read -r runtime device_type version < <(python3 - "$work/devices.json" <<'PY'
import json, re, sys
available=[]
for runtime, devices in json.load(open(sys.argv[1]))["devices"].items():
    m=re.fullmatch(r"com.apple.CoreSimulator.SimRuntime.iOS-([0-9]+)-([0-9]+)(?:-[0-9]+)?",runtime)
    if not m: continue
    ver=tuple(map(int,m.groups()))
    for d in devices:
        typ=d.get("deviceTypeIdentifier","")
        if ver >= (27,2) and typ.startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-") and "Duo" not in typ:
            available.append((ver, d["name"]=="iPhone 18 Pro", runtime,typ))
if not available: sys.exit("No compatible iPhone simulator; not a passing UI result")
ver,_,runtime,typ=max(available)
print(runtime,typ,".".join(map(str,ver)))
PY
)
if [[ "$version" == 27.2 ]]; then
    sed -e 's/iOS: "27.3"/iOS: "27.2"/' -e 's/$(TIDE_TEST_CONDITIONS)/TIDE_OLDER_SIM/' project.yml > "$PWD/RecordImportUI.yml"
    xcodegen generate --spec RecordImportUI.yml
else
    xcodegen generate
fi
device=$(xcrun simctl create "TideImport-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}" "$device_type" "$runtime")
trap 'xcrun simctl shutdown "$device" >/dev/null 2>&1 || true; xcrun simctl delete "$device" >/dev/null 2>&1 || true' EXIT
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
args=(-project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$device"
      -derivedDataPath "$work/DD" ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -parallel-testing-enabled NO
      -only-testing:TideViewerTests/RecordImportControls)
xcodebuild "${args[@]}" build-for-testing > "$work/compile.log" 2>&1 || { grep -E 'error:|BUILD FAILED' "$work/compile.log" | head -40; exit 1; }
xcrun simctl install "$device" "$work/DD/Build/Products/Debug-iphonesimulator/Tide.app"
container=$(xcrun simctl get_app_container "$device" app.raysec.tide data)
mkdir -p "$container/Documents"
python3 -B Tests/RecordImport/make_fixtures.py "$container/Documents"
xcrun simctl privacy "$device" revoke photos app.raysec.tide
rc=0
xcodebuild "${args[@]}" -resultBundlePath "$work/Result.xcresult" test-without-building > "$work/test.log" 2>&1 || rc=$?
grep -E 'Test Case |error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' "$work/test.log" | tee "$out/Test.txt" || true
if [[ "$rc" -ne 0 ]]; then tail -75 "$work/test.log"; exit "$rc"; fi
# Passing the runner alone (e.g. no tests found) isn't passing the importer.
for method in testPickerCancelAndRejectInvalidFiles testSelectValidatePreviewCancelMergeAndRepeat; do
    grep -E "Test Case .*RecordImportControls[. ].*${method}.*passed" "$out/Test.txt" >/dev/null
done
grep -F 'Executed 2 tests, with 0 failures' "$out/Test.txt" >/dev/null
printf 'Verified real document picker preview, explicit import, duplicate handling, cancel/reopen and invalid files on %s.\n' "$version"
