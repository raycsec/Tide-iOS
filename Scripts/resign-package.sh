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
}
sign "$app/PlugIns/TideActivity.appex" TideActivity
sign "$app/PlugIns/TideShare.appex" TideShare
sign "$app" Tide
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
python3 - "$work" <<'PY'
import sys, plistlib, struct
from pathlib import Path
# Read the signed arm64 executable, not codesign's human-readable stdout.
def entitlement(path):
    data=path.read_bytes()
    assert data[:4]==bytes.fromhex("cffaedfe")
    command=32
    for _ in range(struct.unpack_from("<I",data,16)[0]):
        kind,length=struct.unpack_from("<II",data,command)
        if kind==0x1d:
            sig=struct.unpack_from("<I",data,command+8)[0]
            assert struct.unpack_from(">I",data,sig)[0]==0xfade0cc0
            for i in range(struct.unpack_from(">I",data,sig+8)[0]):
                slot,offset=struct.unpack_from(">II",data,sig+12+i*8)
                if slot==5:
                    blob=sig+offset
                    magic,count=struct.unpack_from(">II",data,blob)
                    assert magic==0xfade7171
                    return plistlib.loads(data[blob+8:blob+count])
        command+=length
    raise ValueError("No embedded entitlements in "+path.name)

app=Path(sys.argv[1])/"Payload/Tide.app"
for target,base in [("Tide",app),("TideShare",app/"PlugIns/TideShare.appex")]:
    expected=plistlib.loads((Path("Entitlements")/(target+".entitlements")).read_bytes())
    assert entitlement(base/target)==expected, "App Group metadata missing for "+target
    print("Verified App Group:",target,expected)
assert not list(Path(sys.argv[1]).rglob('embedded.mobileprovision'))
PY
result="$PWD/$dest/Tide-Resign.ipa"
(cd "$work" && /usr/bin/zip -qry "$result" Payload)
shasum -a 256 "$result" | tee -a out/Build.txt
