#!/bin/bash
set -euo pipefail
export HOMEBREW_NO_AUTO_UPDATE=1
mkdir -p build/Payload out Generated
xcrun --sdk iphoneos --show-sdk-version | grep '^27\.'
swift Scripts/icon.swift
command -v xcodegen || brew install xcodegen
xcodegen generate
xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build/DD CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" COMPILER_INDEX_STORE_ENABLE=NO -quiet build
ditto build/DD/Build/Products/Release-iphoneos/Tide.app build/Payload/Tide.app
python3 - <<'PY'
from pathlib import Path
import plistlib
app=Path('build/Payload/Tide.app')
checks=[]
for target in [app,app/'PlugIns/TideShare.appex',app/'PlugIns/TideActivity.appex']:
 p=plistlib.loads((target/'Info.plist').read_bytes())
 assert p['DTSDKName'].startswith('iphoneos27.') and (target/p['CFBundleExecutable']).stat().st_size>10000
 assert not (target/'embedded.mobileprovision').exists()
 checks.append(' '.join([p['CFBundleIdentifier'],p['DTSDKName'],p['MinimumOSVersion']]))
print(checks)
Path('out/Build.txt').write_text('\n'.join(checks))
PY
(cd build && /usr/bin/zip -qry ../out/Tide.ipa Payload)
shasum -a 256 out/Tide.ipa | tee -a out/Build.txt
if test -f Scripts/screens.sh; then bash Scripts/screens.sh; fi
