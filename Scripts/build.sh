#!/bin/bash
set -euo pipefail
export HOMEBREW_NO_AUTO_UPDATE=1
mkdir -p build/Payload out Generated
swiftc -swift-version 5 App/YouTubeNavigation.swift Tests/YouTubeNavigationTest.swift -o build/check-youtube
build/check-youtube
xcrun --sdk iphoneos --show-sdk-version | grep '^27\.'
swiftc -parse-as-library -swift-version 5 Shared/Language.swift Shared/ActivityModel.swift Tests/ActivityTest.swift -o build/check-activity
build/check-activity > build/activity-result.txt
swiftc -parse-as-library -swift-version 5 Shared/Language.swift Shared/ActivityModel.swift Shared/DownloadResults.swift Tests/DownloadResultsTest.swift -o build/check-results
build/check-results >> build/activity-result.txt
swiftc -swift-version 5 -O Shared/TransferStore.swift Tests/TransferStoreTest.swift -o build/check-store
build/check-store >> build/activity-result.txt
swiftc -parse-as-library -swift-version 5 Shared/DownloadBudget.swift Tests/DownloadBudgetTest.swift -o build/check-budget
build/check-budget >> build/activity-result.txt
swiftc -parse-as-library -swift-version 5 Shared/CaptionExport.swift Tests/CaptionExportTest.swift -o build/check-caption
build/check-caption >> build/activity-result.txt
swiftc -parse-as-library -swift-version 5 Shared/StorageMaintenance.swift Shared/DiagnosticLog.swift Tests/StorageMaintenanceTest.swift -o build/check-storage
build/check-storage >> build/activity-result.txt
swiftc -parse-as-library -swift-version 5 Shared/DownloadBudget.swift Shared/Ranges.swift Shared/MediaAssembly.swift Tests/MediaAssemblyTest.swift -o build/check-media
build/check-media >> build/activity-result.txt
for target in APP SHARE; do
  swiftc -parse-as-library -swift-version 5 -D "MAIN_$target" Shared/TransferAdmission.swift Tests/TransferAdmissionTest.swift -o build/check-admission
  build/check-admission >> build/activity-result.txt
  swiftc -parse-as-library -swift-version 5 -D "MAIN_$target" Shared/StorageMaintenance.swift Shared/PreviewLimits.swift Tests/PreviewLimitsTest.swift -o build/check-preview
  build/check-preview >> build/activity-result.txt
done
cat build/activity-result.txt
swift Scripts/icon.swift
command -v xcodegen || brew install xcodegen
xcodegen generate
xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build/DD CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf-with-dsym GCC_GENERATE_DEBUGGING_SYMBOLS=YES -quiet build
ditto build/DD/Build/Products/Release-iphoneos/Tide.app build/Payload/Tide.app
python3 - <<'PY'
from pathlib import Path
import plistlib
app=Path('build/Payload/Tide.app')
assert (app/'LICENSE.md').read_bytes()==Path('LICENSE.md').read_bytes()
checks=[]
identity='app.raysec.tide'
project=Path("Tide.xcodeproj/project.pbxproj").read_text()
for name in ('Tide','TideShare'):
 file=Path('Entitlements',name+'.entitlements')
 assert project.count(str(file))>=2, 'Missing Debug/Release entitlement settings for '+name
 assert plistlib.loads(file.read_bytes())=={'com.apple.security.application-groups':['group.'+identity]}
assert ('static let group="group.'+identity+'"') in Path('Shared/Transfers.swift').read_text()
checks.append('App Group: group.'+identity+' (Tide + TideShare)')
for target,suffix in [(app,''),(app/'PlugIns/TideShare.appex','.share'),(app/'PlugIns/TideActivity.appex','.activity')]:
 p=plistlib.loads((target/'Info.plist').read_bytes())
 assert p['CFBundleIdentifier']==identity+suffix
 assert set(p['UIDeviceFamily'])=={1,2},(suffix,p.get('UIDeviceFamily'))
 if not suffix:
  assert len(p['UISupportedInterfaceOrientations~ipad'])==4 and not p.get('UIRequiresFullScreen',False)
  assert 'processing' in p['UIBackgroundModes']
  assert set(p['BGTaskSchedulerPermittedIdentifiers'])=={identity+'.finalize',identity+'.downloadBatch.*'},p['BGTaskSchedulerPermittedIdentifiers']
  assert '127.0.0.1' not in str(p.get('NSAppTransportSecurity',{}))
  assert p['CFBundleURLTypes'][0]['CFBundleURLName']==identity
 assert p['MinimumOSVersion']=='27.3' and p['DTSDKName'].startswith('iphoneos27.3') and (target/p['CFBundleExecutable']).stat().st_size>10000
 manifest=target/'PrivacyInfo.xcprivacy'
 if suffix!='.activity':
  privacy=plistlib.loads(manifest.read_bytes())
  assert any(row['NSPrivacyAccessedAPIType']=='NSPrivacyAccessedAPICategoryDiskSpace' and 'E174.1' in row['NSPrivacyAccessedAPITypeReasons'] for row in privacy['NSPrivacyAccessedAPITypes'])
 else:
  assert not manifest.exists()
 assert not (target/'embedded.mobileprovision').exists()
 checks.append(' '.join([p['CFBundleIdentifier'],p['DTSDKName'],p['MinimumOSVersion']]))
metadata=(app/'Metadata.appintents/extract.actionsdata').read_bytes()
for intent in ['ImportLink','ResolveTideLink','QueueTideMedia','ClipboardDownload','DownloadStatus','RetryLastDownload','CopyTideCaption','ExportTideCaptions']:
 assert intent.encode() in metadata, intent
print('Intent metadata markers',metadata.lower().count(b'tool'),metadata[:12])
print(checks)
Path('out/Build.txt').write_text('\n'.join(checks)+'\n')
PY
(cd build && /usr/bin/zip -qry ../out/Tide.ipa Payload)
shasum -a 256 out/Tide.ipa | tee -a out/Build.txt
cat build/activity-result.txt >> out/Build.txt
# Keep symbols outside the installable and reject mismatched release builds.
mkdir -p build/Symbols
for product in Tide.app TideShare.appex TideActivity.appex; do
  name=$(echo "$product" | cut -d. -f1)
  dsym="build/DD/Build/Products/Release-iphoneos/$product.dSYM"
  base="build/Payload/Tide.app"
  if [[ "$product" != Tide.app ]]; then base+="/PlugIns/$product"; fi
  binary=$(xcrun dwarfdump --uuid "$base/$name" | awk '{print $2}' | sort)
  symbol=$(xcrun dwarfdump --uuid "$dsym" | awk '{print $2}' | sort)
  test -n "$binary" && test "$binary" = "$symbol" || { echo "Mismatched dSYM for $name"; exit 1; }
  ditto "$dsym" "build/Symbols/$product.dSYM"
  printf 'dSYM %s %s\n' "$name" "$symbol" | tee -a out/Build.txt
done
(cd build && /usr/bin/zip -qry ../out/Tide-dSYM.zip Symbols)
shasum -a 256 out/Tide-dSYM.zip | tee -a out/Build.txt
