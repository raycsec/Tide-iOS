#!/bin/bash
set -euo pipefail
export HOMEBREW_NO_AUTO_UPDATE=1
mkdir -p build/Payload out Generated
# Run independent regressions and compile the iOS targets in one pass.
# A failed check blocks packaging, even when the SDK build succeeded.
: > build/activity-result.txt
check_status=0
check_model() {
  local binary="$1" status=0
  "$binary" >> build/activity-result.txt 2>&1 || status=$?
  if [ "$status" -ne 0 ]; then
    echo "::error::$binary failed with status $status"
    tail -30 build/activity-result.txt
    check_status=1
  fi
}
swiftc -swift-version 5 App/YouTubeNavigation.swift Tests/YouTubeNavigationTest.swift -o build/check-youtube
build/check-youtube
xcrun --sdk iphoneos --show-sdk-version | grep '^27\.'
swiftc -parse-as-library -swift-version 5 Shared/Language.swift Shared/ActivityModel.swift Tests/ActivityTest.swift -o build/check-activity
check_model build/check-activity
swiftc -parse-as-library -swift-version 5 Shared/Language.swift Shared/ActivityModel.swift Shared/DownloadResults.swift Tests/DownloadResultsTest.swift -o build/check-results
check_model build/check-results
swiftc -swift-version 5 -O Shared/TransferStore.swift Tests/TransferStoreTest.swift -o build/check-store
check_model build/check-store
swiftc -parse-as-library -swift-version 5 Shared/DownloadBudget.swift Tests/DownloadBudgetTest.swift -o build/check-budget
check_model build/check-budget
swiftc -parse-as-library -swift-version 5 Shared/CaptionExport.swift Tests/CaptionExportTest.swift -o build/check-caption
check_model build/check-caption
swiftc -parse-as-library -swift-version 5 Shared/StorageMaintenance.swift Shared/DiagnosticLog.swift Tests/StorageMaintenanceTest.swift -o build/check-storage
check_model build/check-storage
swiftc -parse-as-library -swift-version 5 Shared/StorageMaintenance.swift Shared/DownloadWebCache.swift App/StorageInventory.swift Tests/StorageInventoryTest.swift -o build/check-storage-inventory
check_model build/check-storage-inventory
swiftc -parse-as-library -swift-version 5 Shared/HistoryArchive.swift Tests/HistoryArchiveTest.swift -o build/check-history-archive
check_model build/check-history-archive
swiftc -parse-as-library -swift-version 5 Shared/HistorySQLite.swift Tests/HistoryAliasTest.swift -o build/check-history-alias
check_model build/check-history-alias
swiftc -parse-as-library -swift-version 5 Shared/DownloadBudget.swift Shared/Ranges.swift Shared/MediaAssembly.swift Tests/MediaAssemblyTest.swift -o build/check-media
check_model build/check-media
swiftc -parse-as-library -swift-version 6 -D TIDE_PREVIEW_WORK_TEST Shared/PreviewWorkQueue.swift Tests/PreviewWorkTest.swift -o build/check-preview-work
check_model build/check-preview-work
swiftc -parse-as-library -swift-version 6 App/ClipboardPreview.swift Tests/ClipboardPreviewTest.swift -o build/check-clipboard
check_model build/check-clipboard
for target in APP SHARE; do
  swiftc -parse-as-library -swift-version 6 -D "MAIN_$target" -D TIDE_SCHEDULE_TEST Shared/StorageMaintenance.swift Shared/TransferStore.swift Shared/TransferInventory.swift App/StorageSchedule.swift Tests/StartupTest.swift -o build/check-startup
  check_model build/check-startup
  swiftc -parse-as-library -swift-version 5 -D "MAIN_$target" Shared/TransferAdmission.swift Tests/TransferAdmissionTest.swift -o build/check-admission
  check_model build/check-admission
  swiftc -parse-as-library -swift-version 5 -D "MAIN_$target" Shared/StorageMaintenance.swift Shared/PreviewLimits.swift Tests/PreviewLimitsTest.swift -o build/check-preview
  check_model build/check-preview
done
swiftc -parse-as-library -swift-version 5 App/RecordImportReader.swift Tests/RecordImportReaderTest.swift -o build/check-record-import
check_model build/check-record-import
swiftc -parse-as-library -swift-version 5 App/RecordPickerOnce.swift Tests/RecordPickerOnceTest.swift -o build/check-record-handoff
check_model build/check-record-handoff
swiftc -parse-as-library -swift-version 5 App/RecordImportReader.swift App/RecordBackupShelf.swift Tests/RecordBackupShelfTest.swift -o build/check-record-shelf
check_model build/check-record-shelf
bash Scripts/unified-model-checks.sh
cat build/activity-result.txt
swift Scripts/icon.swift
command -v xcodegen || brew install xcodegen
xcodegen generate
xcodebuild -project Tide.xcodeproj -scheme Tide -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build/DD CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf-with-dsym GCC_GENERATE_DEBUGGING_SYMBOLS=YES -quiet build
if [ "$check_status" -ne 0 ]; then
  echo 'Source checks failed. Release packaging stopped.'
  exit 1
fi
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
  assert set(p['BGTaskSchedulerPermittedIdentifiers'])=={identity+'.finalize'},p['BGTaskSchedulerPermittedIdentifiers']
  assert '127.0.0.1' not in str(p.get('NSAppTransportSecurity',{}))
  assert p['CFBundleURLTypes'][0]['CFBundleURLName']==identity
  # Check the built Info.plist, not just the XcodeGen spec.
  backup=next(t for t in p.get('UTExportedTypeDeclarations',[]) if t['UTTypeIdentifier']==identity+'.records')
  assert {'public.data','public.content'} <= set(backup['UTTypeConformsTo'])
  assert 'tidebackup' in backup['UTTypeTagSpecification']['public.filename-extension']
  assert any(d.get('CFBundleTypeRole')=='Viewer' and identity+'.records' in d.get('LSItemContentTypes',[])
             for d in p.get('CFBundleDocumentTypes',[])), 'system document handler missing in release Info.plist'
  assert p.get('UIFileSharingEnabled') and p.get('LSSupportsOpeningDocumentsInPlace')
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
