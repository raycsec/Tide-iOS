#!/bin/bash
# Targeted control check on a clean CI simulator. Run after Scripts/build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/out/controls"
mkdir -p "$out" build
xcrun simctl list devices available --json > build/record-devices.json
read -r device runtime < <(python3 - <<'PY'
import json, re
devices = json.load(open('build/record-devices.json'))['devices']
def phones():
    for key, rows in devices.items():
        match = re.search(r'iOS-(\d+)-(\d+)', key)
        if not match:
            continue
        version = tuple(map(int, match.groups()))
        for dev in rows:
            if version >= (27, 2) and dev['name'].startswith('iPhone') and 'Duo' not in dev['name']:
                yield version, dev['name'] == 'iPhone 18 Pro', dev['name'], dev['udid']
candidates = list(phones())
if not candidates:
    raise SystemExit('No supported iPhone simulator available: ' + ', '.join(devices))
version, _, _, udid = max(candidates)
print(udid, '.'.join(map(str, version)))
PY
)
echo "Tide controls on iOS $runtime"
if [ "$runtime" = 27.2 ]; then
  sed -e 's/iOS: "27.3"/iOS: "27.2"/' -e 's/$(TIDE_TEST_CONDITIONS)/TIDE_OLDER_SIM/' project.yml > UITest.yml
  xcodegen generate --spec UITest.yml
fi
xcrun simctl boot "$device" || true
trap 'xcrun simctl shutdown "$device" >/dev/null 2>&1 || true' EXIT
settings=(-project Tide.xcodeproj -scheme Tide -configuration Debug
          -destination "platform=iOS Simulator,id=$device" -derivedDataPath build/RecordSimulator
          ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO -parallel-testing-enabled NO
          -only-testing:TideViewerTests/RecordInteractionControls)
if ! xcodebuild "${settings[@]}" build-for-testing > build/record-compile.log 2>&1; then
  grep -E 'error:|BUILD FAILED' build/record-compile.log | head -35 || true
  tail -18 build/record-compile.log
  exit 1
fi
xcrun simctl bootstatus "$device" -b
xcrun simctl ui "$device" appearance dark
xcrun simctl install "$device" build/RecordSimulator/Build/Products/Debug-iphonesimulator/Tide.app
xcrun simctl privacy "$device" revoke photos app.raysec.tide
result="build/RecordControls-$(uuidgen).xcresult"
status=0
xcodebuild "${settings[@]}" -resultBundlePath "$result" test-without-building > build/record-test.log 2>&1 || status=$?
grep -E 'TIDE-UI|Test Case |error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)' build/record-test.log | cut -c 1-320 | tee "$out/Test.txt" || true
if [ "$status" -ne 0 ]; then tail -105 build/record-test.log | cut -c 1-260; fi
shots="$result-shots"
xcrun xcresulttool export attachments --path "$result" --output-path "$shots"
python3 - "$shots" "$out" "$status" <<'PY'
import json, pathlib, shutil, subprocess, sys
folder, out = map(pathlib.Path, sys.argv[1:3])
names = ['TideCleanup', 'TideHistoryActions', 'TideHistoryCapsule', 'TideDownloadActions', 'TideDownloadCapsule']
saved = set()
for test in json.loads((folder/'manifest.json').read_text()):
    for row in test.get('attachments', []):
        name = next((n for n in names if n in row.get('suggestedHumanReadableName','')), None)
        if not name:
            continue
        src = folder / row['exportedFileName']
        dest = out / (name + '.png')
        if src.read_bytes().startswith(b'\x89PNG\r\n\x1a\n'):
            shutil.copyfile(src, dest)
        else:
            subprocess.run(['sips', '-s', 'format', 'png', str(src), '--out', str(dest)], check=True)
        saved.add(name)
print('Saved UI screenshots', sorted(saved))
if int(sys.argv[3]) == 0 and saved != set(names):
    raise SystemExit('Missing test screenshot')
PY
exit "$status"
