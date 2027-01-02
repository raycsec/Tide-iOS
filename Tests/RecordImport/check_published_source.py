"""Independently re-read the three synthetic documents before and after each real import.

receipt.json is returned by the *separate* helper's native Save picker. Never
feed this path to Tide. Refuse paths outside the exact disposable simulator
data root or in either app's own container; never enumerate other documents.
"""
import hashlib
import json
from pathlib import Path
import sys
from make_fixtures import archive

SHELF = "Tide QA Backups"
STEMS = ("TideExternalCopy", "TideExternalOriginal", "TideExternalHandoff")

def check(device_data: Path, source_container: Path, tide_container: Path):
    device_data = device_data.resolve(strict=True)
    source_container, tide_container = [p.resolve(strict=True) for p in (source_container, tide_container)]
    assert device_data.name == "data"
    assert all(p.is_relative_to(device_data) for p in (source_container, tide_container))
    assert source_container != tide_container
    receipt = json.loads((source_container/"Library/Application Support/qa-publication.json").read_text())
    dest = Path(receipt["destination"]).resolve(strict=True)
    assert dest.is_dir() and dest.name == SHELF and receipt["folder"] == SHELF
    assert dest.is_relative_to(device_data)
    assert not any(dest.is_relative_to(app) for app in (source_container, tide_container))
    data = archive()
    digest = hashlib.sha256(data).hexdigest()
    assert receipt["sha256"] == digest and receipt["count"] == len(STEMS)
    ctrl = tide_container/"Documents/记录备份/TidePickerValid.tidebackup"
    assert ctrl.is_file() and not ctrl.is_symlink() and ctrl.read_bytes() == data
    observed={}
    for stem in STEMS:
        name = stem + ".tidebackup"
        f = dest/name
        assert f.is_file() and not f.is_symlink() and f.read_bytes() == data
        assert not (f.stat().st_mode & 0o222), "Provider fixture is not a read-only original"
        assert not (tide_container/"Documents"/name).exists()
        assert not (source_container/"Documents"/name).exists()
        observed[name] = {"sha256":digest,"mode":oct(f.stat().st_mode & 0o777),
                          "bytes": f.stat().st_size,"mtime_ns":f.stat().st_mtime_ns}
    return {"published_by":"system-export", "folder":SHELF, "files":observed}
if __name__=="__main__":
    print(json.dumps(check(*(Path(arg) for arg in sys.argv[1:])),sort_keys=True))
