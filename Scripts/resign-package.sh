#!/bin/bash
# Keep the normal unsigned payload intact. A second copy carries entitlement
# metadata in local ad hoc signatures, for tools that inspect input signatures.
# The copy has no Apple distribution identity or embedded provisioning profiles.
set -euo pipefail
dest=out/Tide-Resign
mkdir -p "$dest/Entitlements"
cp Entitlements/Tide.entitlements Entitlements/TideShare.entitlements "$dest/Entitlements/"
cp Entitlements/Tide.entitlements "$dest/Tide-AppGroup.plist"
cp Entitlements/README.md "$dest/README.md"
work=$(mktemp -d "$PWD/build/Resign.XXXXXXXX")
ditto build/Payload "$work/Payload"
app="$work/Payload/Tide.app"
sign() {
  local path=$1 name=$2
  set -- --force --sign - --timestamp=none
  if [ "$name" != TideActivity ]; then
    set -- "$@" --entitlements "Entitlements/$name.entitlements" --generate-entitlement-der
  fi
  /usr/bin/codesign "$@" "$path"
  /usr/bin/codesign --verify --strict --verbose=2 "$path"
  if [ "$name" != TideActivity ]; then
    /usr/bin/codesign --display --entitlements - "$path" > "$work/$name.plist"
  fi
}
sign "$app/PlugIns/TideActivity.appex" TideActivity
sign "$app/PlugIns/TideShare.appex" TideShare
sign "$app" Tide
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
python3 - "$work" <<'PY'
import sys, plistlib
from pathlib import Path
for target in ('Tide', 'TideShare'):
    actual=plistlib.loads((Path(sys.argv[1])/(target+'.plist')).read_bytes())
    expected=plistlib.loads((Path('Entitlements')/(target+'.entitlements')).read_bytes())
    assert actual==expected, 'App Group metadata missing for '+target
    print('Verified local signature metadata:',target,actual)
assert not list(Path(sys.argv[1]).rglob('embedded.mobileprovision'))
PY
result="$PWD/$dest/Tide-Resign.ipa"
(cd "$work" && /usr/bin/zip -qry "$result" Payload)
shasum -a 256 "$result" | tee -a out/Build.txt
