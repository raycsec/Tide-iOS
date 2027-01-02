#!/bin/bash
# New simulator, no individual user's Files, no release/credentials/network fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
export HOMEBREW_NO_AUTO_UPDATE=1
mkdir -p build/record-import out/record-import Generated
work="$PWD/build/record-import"
out="$PWD/out/record-import"
# No diagnostic host query is required between boot and compilation. Bound
# the actual work instead; its failure remains a failure, not an inferred pass.
current_group=preflight
native_operation() {
    local stage="$1"; shift
    if [[ "${TIDE_EXACT_RUNTIME273:-0}" == 1 ]]; then
        python3 -B Scripts/record-native-command.py "$stage" "$current_group" "$@"
    else
        "$@"
    fi
}
device_operation() {
    local op="$1" stage="$1"; shift
    [[ "$op" != spawn ]] || stage=stage-logs
    native_operation "$stage" xcrun simctl "$op" "$@"
}
capture_build() {
    local label="$1"; shift
    if [[ "${TIDE_EXACT_RUNTIME273:-0}" == 1 && "$1" == xcodebuild ]]; then
        set -- python3 -B Scripts/record-native-command.py "$label" "$current_group" "$@"
    fi
    bash Scripts/record-import-build-stage.sh "$label" "$work/$label.log" "$out/$label-diagnostics.txt" "$@"
}
if [[ "${1:-all}" == "fixture-typecheck" ]]; then
    # The same SDK (DEVELOPER_DIR), simulator condition, Swift language
    # version and minimal strict concurrency as the simulator-only target.
    sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
    sdk_version=$(xcrun --sdk iphonesimulator --show-sdk-version)
    capture_build source-typecheck xcrun --sdk iphonesimulator swiftc -typecheck -parse-as-library \
        -swift-version 5 -strict-concurrency=minimal -sdk "$sdk" \
        -target "$(uname -m)-apple-ios${sdk_version}-simulator" Tests/RecordImportSource/SourceApp.swift
    echo "Simulator fixture Swift SDK type-check passed; this is not a Files test."
    exit 0
fi
swiftc -parse-as-library -swift-version 5 App/RecordImportReader.swift Tests/RecordImportReaderTest.swift -o "$work/reader"
"$work/reader"
swiftc -parse-as-library -swift-version 5 App/RecordPickerOnce.swift Tests/RecordPickerOnceTest.swift -o "$work/handoff"
"$work/handoff"
swiftc -parse-as-library -swift-version 5 App/RecordImportReader.swift App/RecordBackupShelf.swift Tests/RecordBackupShelfTest.swift -o "$work/folder-shelf"
"$work/folder-shelf"
swiftc -parse-as-library -swift-version 5 App/RecordPickerStart.swift Tests/RecordPickerStartTest.swift -o "$work/picker-start"
"$work/picker-start"
python3 -B -m unittest discover -s Tests/RecordImport -p test_published_source.py
swift Scripts/icon.swift
command -v xcodegen >/dev/null || brew install xcodegen
exact=${TIDE_EXACT_RUNTIME273:-0}
if [[ "$exact" == 1 ]]; then
    # The registered runtime, not the 27.3 SDK, selects this destination.
    # Don't require a pre-created default phone. The fresh device below must
    # actually boot on the exact final build and be present in that runtime.
    [[ "${1:-all}" == all || ( "${1:-all}" == paired-observation && "${TIDE_MANUAL_PROVIDER_PROBE:-}" == 1 ) ]] || { echo "The exact-runtime job must run both complete shards."; exit 2; }
    runtime=com.apple.CoreSimulator.SimRuntime.iOS-27-3
    device_type=com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro
    version=27.3
else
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
fi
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
    current_group="$1"
    if [[ "$exact" == 1 ]]; then
        # One explicitly bound new device per group; no "booted" alias or
        # global post-boot inventory. Final exact destination proof is mandatory in each XCResult.
        device=$(python3 -B Scripts/record-runtime-proof.py create "$1")
        python3 -B Scripts/record-runtime-proof.py boot "$1" "$device"
    else
        device=$(xcrun simctl create "TideImport-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-$1" "$device_type" "$runtime")
        xcrun simctl boot "$device"
        xcrun simctl bootstatus "$device" -b
    fi
    args=(-project Tide.xcodeproj -scheme Tide -configuration Debug -destination "platform=iOS Simulator,id=$device"
          -derivedDataPath "$work/DD" ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -parallel-testing-enabled NO)
}
clean_device() {
    # Leave evidence even when the service no longer answers. Never kill the
    # host service or delete another simulator to make a test pass.
    if [[ -n "$device" ]]; then
        device_operation shutdown "$device" >/dev/null 2>&1 || true
        device_operation delete "$device" >/dev/null 2>&1 || true
        device=""
    fi
}
trap clean_device EXIT
if [[ "${1:-all}" == paired-observation ]]; then
    [[ "$exact" == 1 && "${TIDE_MANUAL_PROVIDER_PROBE:-}" == 1 && "${TIDE_COMPARE_OWN_PROVIDER:-}" == 1 ]] || exit 2
    new_device OriginalFiles
elif [[ "$exact" == 1 ]]; then new_device OwnedLocal; else new_device first; fi
capture_build compile xcodebuild "${args[@]}" build-for-testing
# Run each export path from an independently installed app on this job's
# private simulator. Never uninstall from a user-provided device. One build,
# independent xcresults: failure in a provider must not hide the app-local result.
app_bundle="$work/DD/Build/Products/Debug-iphonesimulator/Tide.app"
# Materialize a SOURCE outside Tide's own sandbox. An installed second
# simulator app exposes its Documents directory through Apple's Files.
capture_build source-build xcodebuild -project Tide.xcodeproj -scheme TideImportTestSource -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$work/DDSource" \
  ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO build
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
    device_operation install "$device" "$source_app"
    source_container=$(device_operation get_app_container "$device" app.raysec.tide.test-import-source data)
    # Write a single synthetic, private seed only. The helper itself will
    # publish each document through an actual user-confirmed native export.
    mkdir -p "$source_container/Library/Application Support"
    python3 -B - "$source_container/Library/Application Support/qa-seed.bin" <<'FIXTURES'
import sys
from pathlib import Path
sys.path.insert(0, "Tests/RecordImport")
from make_fixtures import archive
with Path(sys.argv[1]).open("xb") as f:
    f.write(archive())
FIXTURES
    device_operation launch "$device" app.raysec.tide.test-import-source
}
# Run fixture setup as its own real UI test. This isolates provider setup
# failures from the import result and gives us an independent byte baseline.
# Private source paths are not logged or passed into the recipient app.
publish_external() {
    local label="$1" container="$2" device_data
    device_data=$(python3 - "$container" "$device" <<'ROOT'
from pathlib import Path
import sys
where=Path(sys.argv[1]).resolve(strict=True)
hits=[p for p in where.parents if p.name=="data" and p.parent.name.lower()==sys.argv[2].lower()]
assert len(hits)==1
print(hits[0])
ROOT
)
    # No broad filesystem search: only the native export receipt's synthetic
    # file names are checked under this specific disposable simulator.
    if ! native_operation fixture-publish xcodebuild "${args[@]}" -only-testing:TideViewerTests/RecordImportControls/testPublishFixtureThroughSystemFiles \
          -resultBundlePath "$work/$label-Publish.xcresult" test-without-building > "$work/$label-Publish.log" 2>&1; then
        grep -E 'TIDEFILES |Test Case |error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' \
            "$work/$label-Publish.log" > "$out/$label-Publish.txt" || true
        python3 -B Scripts/record-files-diagnostics.py "$work/$label-Publish.log" "$out/$label-Publish-first-failure.txt" || true
        echo "External fixture not published; no import result for $label." >&2
        return 1
    fi
    grep -E 'Test Case .*testPublishFixtureThroughSystemFiles.*passed' "$work/$label-Publish.log" >/dev/null || return 1
    if [[ "$exact" == 1 ]]; then
        python3 -B Scripts/record-runtime-proof.py result "$label-Publish" "$label" || return 1
    fi
    python3 -B Tests/RecordImport/check_published_source.py "$device_data" "$source_container" "$container" \
        > "$work/$label-before.json.tmp" || return 1
    mv "$work/$label-before.json.tmp" "$out/$label-before.json" || return 1
    printf '%s' "$device_data" > "$work/$label-device-root"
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
    device_operation install "$device" "$app_bundle"
    container=$(device_operation get_app_container "$device" app.raysec.tide data)
    mkdir -p "$container/Documents"
    python3 -B Tests/RecordImport/make_fixtures.py "$container/Documents"
    if [[ "$label" == OwnedLocal ]]; then
        # This seventh, independent destination cannot prewarm the original six.
        python3 -B Tests/RecordImport/check_owned_files.py "$container/Documents" --create > "$work/owned-before.tmp"
        mv "$work/owned-before.tmp" "$out/OwnedLocal-before.json"
    fi
    case "$label" in
      ExternalFiles|DocumentOpen)
        if ! publish_external "$label" "$container"; then
            status=1
            clean_device
            return 0
        fi ;;
    esac
    test ! -e "$container/Documents/记录备份/拾流记录.tidebackup"
    if [[ "${TIDE_MANUAL_PROVIDER_PROBE:-}" == 1 ]]; then
        python3 -B Scripts/tide74-triage.py snapshot "$container" "$source_container" "$out/probe-before.json"
    fi
    local start_time
    start_time="$(date '+%Y-%m-%d %H:%M:%S')"
    device_operation privacy "$device" revoke photos app.raysec.tide
    native_operation product-tests xcodebuild "${args[@]}" "${filters[@]}" -resultBundlePath "$work/$label.xcresult" test-without-building > "$work/$label.log" 2>&1 || rc=$?
    if [[ "${TIDE_MANUAL_PROVIDER_PROBE:-}" == 1 ]]; then
        local mid_receiver mid_publisher
        mid_receiver=$(device_operation get_app_container "$device" app.raysec.tide data)
        mid_publisher=$(device_operation get_app_container "$device" app.raysec.tide.test-import-source data)
        python3 -B Scripts/tide74-triage.py snapshot "$mid_receiver" "$mid_publisher" "$out/probe-after-original.json"
    fi
    # Capture the mandatory actual destination before optional diagnostic logs.
    if [[ "$exact" == 1 ]]; then
        python3 -B Scripts/record-runtime-proof.py result "$label" "$label" || status=1
    fi
    # Only our own static stage names/numeric codes from this disposable
    # simulator. Do not collect general unified logs or File Provider URLs.
    device_operation spawn "$device" log show --style compact --info --start "$start_time" --predicate \
        'subsystem == "app.raysec.tide" AND category == "RecordImport"' \
        > "$out/$label-stages.log" 2>/dev/null || true
    grep -E 'TIDEFILES |Test Case |error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' "$work/$label.log" > "$out/$label.txt" || true
    cat "$out/$label.txt" | tee -a "$out/Test.txt"
    if [[ "$rc" -ne 0 ]]; then
        python3 -B Scripts/record-files-diagnostics.py "$work/$label.log" "$out/$label-first-failure.txt" || true
        tail -75 "$work/$label.log"; status=1
    fi
    for method in "$@"; do
        if ! grep -E "Test Case .*${suite}[. ].*${method}.*passed" "$out/$label.txt" >/dev/null; then status=1; fi
    done
    if ! grep -E "Executed ${expected} tests?, with 0 failures" "$out/$label.txt" >/dev/null; then status=1; fi
    container=$(device_operation get_app_container "$device" app.raysec.tide data)
    case "$label" in
      ExternalFiles|DocumentOpen)
        if ! python3 -B Tests/RecordImport/check_published_source.py "$(cat "$work/$label-device-root")" \
           "$source_container" "$container" > "$out/$label-after.json" ||
           ! cmp -s "$out/$label-before.json" "$out/$label-after.json"; then
            echo "FAIL: external source/control bytes or metadata changed during $label" >&2
            status=1
        fi ;;
    esac
    if [[ "$label" == ExportFiles || "$label" == ExportShelf || "$label" == OwnedLocal ]]; then
        # Re-resolve the application container after its real relaunch. Never
        # copy any IPA/user backup into the name being verified.
        container=$(device_operation get_app_container "$device" app.raysec.tide data)
        if ! python3 -B Scripts/record-import-verify.py "$container/Documents/记录备份/拾流记录.tidebackup" "$out/$label-export.json"; then status=1; fi
    fi
    if [[ "$label" == OwnedLocal ]]; then
        if python3 -B Tests/RecordImport/check_owned_files.py "$container/Documents" > "$work/owned-after.tmp"; then
            mv "$work/owned-after.tmp" "$out/OwnedLocal-after.json"
        else
            status=1
        fi
        python3 -B Scripts/record-runtime-proof.py owned || status=1
    fi
    if [[ "$exact" == 1 && "$label" == OriginalFiles && "$rc" -ne 0 &&
          "${TIDE_COMPARE_OWN_PROVIDER:-0}" == 1 ]]; then
        # Diagnostic only: do not mutate product status, original proofs or
        # destination; do not classify a missing row as a provider denial.
        local compare_status=0
        native_operation product-tests xcodebuild "${args[@]}" \
            -only-testing:TideViewerTests/RecordImportControls/testStandaloneFilesSeesSameOwnedBackup \
            -resultBundlePath "$work/IndependentFiles.xcresult" test-without-building \
            > "$work/IndependentFiles.log" 2>&1 || compare_status=$?
        grep -E 'TIDEFILES |Test Case |error:|Executed [0-9]+ test' "$work/IndependentFiles.log" \
            > "$out/IndependentFiles.txt" || true
        python3 -B Scripts/record-runtime-proof.py control "$compare_status" || echo "No verified cross-process observation."
        echo "Independent Files diagnostic exited $compare_status; original failure remains."
    fi
    if [[ "${TIDE_MANUAL_PROVIDER_PROBE:-}" == 1 ]]; then
        # Same device, separate process/control. Keep the original failure.
        local sibling_rc=0
        native_operation product-tests xcodebuild "${args[@]}" \
            -only-testing:TideViewerTests/RecordImportControls/testStandaloneSiblingAppContainerMarker \
            -resultBundlePath "$work/SiblingFiles.xcresult" test-without-building \
            > "$work/SiblingFiles.log" 2>&1 || sibling_rc=$?
        grep -E 'TIDEFILES |Test Case |error:|Executed [0-9]+ test' "$work/SiblingFiles.log" > "$out/SiblingFiles.txt" || true
        python3 -B Scripts/tide74-triage.py sibling "$sibling_rc" || status=1
        container=$(device_operation get_app_container "$device" app.raysec.tide data)
        source_container=$(device_operation get_app_container "$device" app.raysec.tide.test-import-source data)
        python3 -B Scripts/tide74-triage.py snapshot "$container" "$source_container" "$out/probe-after.json"
        python3 -B Scripts/tide74-triage.py identities "$out" || status=1
    fi
    clean_device
}
run_original_files() {
    run_group OriginalFiles RecordImportControls testOriginalPickerDiscardsPreviewWithoutWriting
}
# The separately admitted manual probe never creates the original aggregate
# or qualifies a release; it records even the negatives and preserves rc.
if [[ "${1:-all}" == paired-observation ]]; then
    run_original_files
    exit "$status"
fi
# Prioritize the independent source and the byte-identical local control;
# never stop a failed original/copy test from producing the other evidence.
# Two disjoint four-case acceptance shards. Neither substitutes a local pass
# for the other shard or reuses the current user's or a stale device.
case "${1:-all}" in a|b|all) ;; *) exit 2;; esac
if [[ "$exact" == 1 ]]; then
    run_group OwnedLocal RecordImportControls testOwnedRootBrowseGenuineExport
fi
if [[ "${1:-all}" != b ]]; then
    run_group ExternalFiles RecordImportControls testCrossContainerCopyAndOpenInPlace testExternalFolderGrantListsAndReadsChild
    # Preserve independent original outcomes. A failed gate keeps the run
    # red; it must not hide previously unexecuted groups or turn a different
    # entry point into a passing substitute for an original case.
    if [[ "$exact" == 1 ]]; then
        python3 -B Scripts/record-cold-prerequisite.py ExternalFiles "$out" || status=1
    fi
    run_original_files
    if [[ "$exact" == 1 ]]; then
        python3 -B Scripts/record-cold-prerequisite.py OriginalFiles "$out" || status=1
    fi
    run_group ExportShelf RecordImportControls testActualExportThenLocalShelfCancelAndRelaunch
fi
if [[ "${1:-all}" != a ]]; then
    run_group DocumentOpen RecordDocumentHandoffTests testFilesOpensExternalBackupForPreviewAndMerge
    run_group Legacy RecordImportControls testPickerCancelAndRejectInvalidFiles testSelectValidatePreviewCancelMergeAndRepeat
    run_group ExportFiles RecordImportControls testActualExportThenSystemFilesSelectionAndMerge
fi
if [[ "$status" -ne 0 ]]; then exit 1; fi
if [[ "$exact" == 1 ]]; then
    python3 -B Scripts/record-runtime-proof.py aggregate
fi
printf 'Verified every selected case in shard %s on iOS %s. All shards must pass before publishing.\n' "${1:-all}" "$version"
