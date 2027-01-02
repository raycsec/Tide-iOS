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
# Each group owns one new, disposable Files provider registration. Removing
# and reinstalling Tide on one booted device preserved the old Documents
# location: the failure recording showed its empty, cached "Tide" folder
# while verification found the real export in the *new* container.
device=""
new_device() {
    device=$(xcrun simctl create "TideImport-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-$1" "$device_type" "$runtime")
    xcrun simctl boot "$device"
    xcrun simctl bootstatus "$device" -b
    args=(-project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$device"
          -derivedDataPath "$work/DD" ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -parallel-testing-enabled NO)
}
clean_device() {
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device" >/dev/null 2>&1 || true
        device=""
    fi
}
trap clean_device EXIT
new_device first
xcodebuild "${args[@]}" build-for-testing > "$work/compile.log" 2>&1 || { grep -E 'error:|BUILD FAILED' "$work/compile.log" | head -40; exit 1; }
# Run each export path from an independently installed app on this job's
# private simulator. Never uninstall from a user-provided device. One build,
# independent xcresults: failure in a provider must not hide the app-local result.
app_bundle="$work/DD/Build/Products/Debug-iphonesimulator/Tide.app"
# Materialize a SOURCE outside Tide's own sandbox. An installed second
# simulator app exposes its Documents directory through Apple's Files.
xcodebuild -project Tide.xcodeproj -scheme TideImportTestSource -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$work/DDSource" \
  ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO build > "$work/source-build.log" 2>&1 || {
  tail -40 "$work/source-build.log"; exit 1;
}
source_app="$work/DDSource/Build/Products/Debug-iphonesimulator/TideImportTestSource.app"
python3 -B - "$app_bundle/Info.plist" "$source_app/Info.plist" > "$out/DocumentTypes.json" <<'PLISTS'
import json, plistlib, sys
app, source = (plistlib.load(open(path, "rb")) for path in sys.argv[1:])
backup = "app.raysec.tide.records"
for plist in (app, source):
    assert plist.get("UIFileSharingEnabled") and plist.get("LSSupportsOpeningDocumentsInPlace")
assert app["CFBundleIdentifier"] == "app.raysec.tide"
assert source["CFBundleIdentifier"] == "app.raysec.tide.test-import-source"
assert not source.get("CFBundleDocumentTypes")
registered = next(v for v in app["UTExportedTypeDeclarations"] if v["UTTypeIdentifier"] == backup)
assert "tidebackup" in registered["UTTypeTagSpecification"]["public.filename-extension"]
assert "public.data" in registered["UTTypeConformsTo"]
assert any(v.get("CFBundleTypeRole") == "Viewer" and backup in v.get("LSItemContentTypes", [])
           for v in app["CFBundleDocumentTypes"])
print(json.dumps({"handler": app["CFBundleIdentifier"], "external_source": source["CFBundleIdentifier"],
                  "backup_uti": registered, "file_type_roles": app["CFBundleDocumentTypes"]}))
PLISTS
prepare_external_source() {
xcrun simctl install "$device" "$source_app"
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
for name in ("TideExternalCopy", "TideExternalOriginal", "TideExternalHandoff"):
    f = folder / (name + ".tidebackup")
    f.write_bytes(data)
    f.chmod(0o444)
FIXTURES
xcrun simctl terminate "$device" app.raysec.tide.test-import-source
}
status=0
: > "$out/Test.txt"
run_group() {
    local label="$1" suite="$2"
    shift 2
    local container rc=0 method expected="$#" filters=()
    for method in "$@"; do filters+=("-only-testing:TideViewerTests/$suite/$method"); done
    # Reuse only the compiled binaries, never Files' provider process,
    # navigation history, installed app container, or first-login state.
    if [[ -z "$device" ]]; then new_device "$label"; fi
    prepare_external_source
    xcrun simctl install "$device" "$app_bundle"
    container=$(xcrun simctl get_app_container "$device" app.raysec.tide data)
    mkdir -p "$container/Documents"
    python3 -B Tests/RecordImport/make_fixtures.py "$container/Documents"
    # Identical bytes at the two independent import locations; external names
    # ONLY in the helper container, no file-URL injection into Tide.
    python3 -B Tests/RecordImport/check_external_control.py "$source_container/Documents" \
        "$container/Documents/记录备份/TidePickerValid.tidebackup" > "$out/$label-before.json"
    test ! -e "$container/Documents/记录备份/拾流记录.tidebackup"
    local start_time
    start_time="$(date '+%Y-%m-%d %H:%M:%S')"
    xcrun simctl privacy "$device" revoke photos app.raysec.tide
    xcodebuild "${args[@]}" "${filters[@]}" -resultBundlePath "$work/$label.xcresult" test-without-building > "$work/$label.log" 2>&1 || rc=$?
    # Only our own static stage names/numeric codes from this disposable
    # simulator. Do not collect general unified logs or File Provider URLs.
    xcrun simctl spawn "$device" log show --style compact --info --start "$start_time" --predicate \
        'subsystem == "app.raysec.tide" AND category == "RecordImport"' \
        > "$out/$label-stages.log" 2>/dev/null || true
    grep -E 'TIDEFILES |Test Case |error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' "$work/$label.log" > "$out/$label.txt" || true
    cat "$out/$label.txt" | tee -a "$out/Test.txt"
    if [[ "$rc" -ne 0 ]]; then tail -75 "$work/$label.log"; status=1; fi
    for method in "$@"; do
        if ! grep -E "Test Case .*${suite}[. ].*${method}.*passed" "$out/$label.txt" >/dev/null; then status=1; fi
    done
    if ! grep -E "Executed ${expected} tests?, with 0 failures" "$out/$label.txt" >/dev/null; then status=1; fi
    container=$(xcrun simctl get_app_container "$device" app.raysec.tide data)
    if ! python3 -B Tests/RecordImport/check_external_control.py "$source_container/Documents" \
        "$container/Documents/记录备份/TidePickerValid.tidebackup" > "$out/$label-after.json" ||
       ! cmp -s "$out/$label-before.json" "$out/$label-after.json"; then
        echo "FAIL: source/control bytes changed during $label" >&2
        status=1
    fi
    if [[ "$label" == ExportFiles || "$label" == ExportShelf ]]; then
        # Re-resolve the application container after its real relaunch. Never
        # copy any IPA/user backup into the name being verified.
        container=$(xcrun simctl get_app_container "$device" app.raysec.tide data)
        if ! python3 -B Scripts/record-import-verify.py "$container/Documents/记录备份/拾流记录.tidebackup" "$out/$label-export.json"; then status=1; fi
    fi
    clean_device
}
# Prioritize the independent source and the byte-identical local control;
# never stop a failed original/copy test from producing the other evidence.
run_group ExternalFiles RecordImportControls testCrossContainerCopyAndOpenInPlace testExternalFolderGrantListsAndReadsChild
run_group ExportShelf RecordImportControls testActualExportThenLocalShelfCancelAndRelaunch
run_group DocumentOpen RecordDocumentHandoffTests testFilesOpensExternalBackupForPreviewAndMerge
run_group Legacy RecordImportControls testPickerCancelAndRejectInvalidFiles testSelectValidatePreviewCancelMergeAndRepeat
run_group OriginalFiles RecordImportControls testOriginalPickerDiscardsPreviewWithoutWriting
run_group ExportFiles RecordImportControls testActualExportThenSystemFilesSelectionAndMerge
if [[ "$status" -ne 0 ]]; then exit 1; fi
printf 'Verified external copy/original, scoped directory, document handoff, original negative/duplicate gates and both exports on iOS %s.\n' "$version"
