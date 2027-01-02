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
swiftc -parse-as-library -swift-version 5 App/RecordPickerOnce.swift Tests/RecordPickerOnceTest.swift -o "$work/handoff"
"$work/handoff"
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
      -derivedDataPath "$work/DD" ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -parallel-testing-enabled NO)
xcodebuild "${args[@]}" build-for-testing > "$work/compile.log" 2>&1 || { grep -E 'error:|BUILD FAILED' "$work/compile.log" | head -40; exit 1; }
# Run each export path from an independently installed app on this job's
# private simulator. Never uninstall from a user-provided device. One build,
# four xcresults: failure in a provider must not hide the app-local result.
app_bundle="$work/DD/Build/Products/Debug-iphonesimulator/Tide.app"
# Materialize a SOURCE outside Tide's own sandbox. An installed second
# simulator app exposes its Documents directory through Apple's Files.
xcodebuild -project Tide.xcodeproj -scheme TideImportTestSource -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$work/DDSource" \
  ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO build > "$work/source-build.log" 2>&1 || {
  tail -40 "$work/source-build.log"; exit 1;
}
xcrun simctl install "$device" "$work/DDSource/Build/Products/Debug-iphonesimulator/TideImportTestSource.app"
xcrun simctl launch "$device" app.raysec.tide.test-import-source
source_container=$(xcrun simctl get_app_container "$device" app.raysec.tide.test-import-source data)
mkdir -p "$source_container/Documents"
python3 -B - "$source_container/Documents" <<'FIXTURES'
import sys
from pathlib import Path
sys.path.insert(0, "Tests/RecordImport")
from make_fixtures import archive
folder = Path(sys.argv[1])
data = archive()
assert folder.name == "Documents"
for name in ("TideExternalCopy", "TideExternalOriginal"):
    (folder / (name + ".tidebackup")).write_bytes(data)
FIXTURES
xcrun simctl terminate "$device" app.raysec.tide.test-import-source
status=0
: > "$out/Test.txt"
run_group() {
    local label="$1"
    shift
    local container rc=0 method expected="$#" filters=()
    for method in "$@"; do filters+=("-only-testing:TideViewerTests/RecordImportControls/$method"); done
    if [[ "$label" != Legacy ]]; then
        xcrun simctl uninstall "$device" app.raysec.tide
    fi
    xcrun simctl install "$device" "$app_bundle"
    container=$(xcrun simctl get_app_container "$device" app.raysec.tide data)
    mkdir -p "$container/Documents"
    python3 -B Tests/RecordImport/make_fixtures.py "$container/Documents"
    test ! -e "$container/Documents/记录备份/拾流记录.tidebackup"
    xcrun simctl privacy "$device" revoke photos app.raysec.tide
    xcodebuild "${args[@]}" "${filters[@]}" -resultBundlePath "$work/$label.xcresult" test-without-building > "$work/$label.log" 2>&1 || rc=$?
    # Only our own static stage names/numeric codes from this disposable
    # simulator. Do not collect general unified logs or File Provider URLs.
    xcrun simctl spawn "$device" log show --style compact --last 10m --predicate \
        'subsystem == "app.raysec.tide" AND category == "RecordImport"' \
        > "$work/$label-stages.log" 2>/dev/null || true
    grep -E 'Test Case |error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' "$work/$label.log" > "$out/$label.txt" || true
    cat "$out/$label.txt" | tee -a "$out/Test.txt"
    if [[ "$rc" -ne 0 ]]; then tail -75 "$work/$label.log"; status=1; fi
    for method in "$@"; do
        if ! grep -E "Test Case .*RecordImportControls[. ].*${method}.*passed" "$out/$label.txt" >/dev/null; then status=1; fi
    done
    if ! grep -E "Executed ${expected} tests?, with 0 failures" "$out/$label.txt" >/dev/null; then status=1; fi
    if [[ "$label" == ExportFiles || "$label" == ExportShelf ]]; then
        # Re-resolve the application container after its real relaunch. Never
        # copy any IPA/user backup into the name being verified.
        container=$(xcrun simctl get_app_container "$device" app.raysec.tide data)
        if ! python3 -B Scripts/record-import-verify.py "$container/Documents/记录备份/拾流记录.tidebackup" "$out/$label-export.json"; then status=1; fi
    fi
}
run_group Legacy testPickerCancelAndRejectInvalidFiles testSelectValidatePreviewCancelMergeAndRepeat
run_group ExportFiles testActualExportThenSystemFilesSelectionAndMerge
run_group ExportShelf testActualExportThenLocalShelfCancelAndRelaunch
run_group OriginalFiles testOriginalPickerDiscardsPreviewWithoutWriting
run_group ExternalFiles testCrossContainerCopyAndOpenInPlace
if [[ "$status" -ne 0 ]]; then exit 1; fi
printf 'Verified original negative/duplicate gates and both independently exported files on iOS %s.\n' "$version"
