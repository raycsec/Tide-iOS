"""CI-only invariant: same v1 bytes in distinct local/external containers."""
import hashlib
import json
from pathlib import Path
import sys
from make_fixtures import archive

def check(source, local):
    assert source.is_dir() and source.name == "Documents"
    assert local.name == "TidePickerValid.tidebackup"
    local_root = local.parent.parent.resolve()
    source = source.resolve()
    assert local_root.name == "Documents" and local_root != source
    reference = archive()
    expected = hashlib.sha256(reference).hexdigest()
    observed = {}
    for stem in ("TideExternalCopy", "TideExternalOriginal", "TideExternalHandoff"):
        name = stem + ".tidebackup"
        assert not (local_root / name).exists() and not (local.parent / name).exists()
        ext = source / name
        assert ext.is_file() and not ext.is_symlink() and ext.read_bytes() == reference, name
        observed[name] = expected
    assert local.is_file() and not local.is_symlink() and local.read_bytes() == reference
    return {"fixture_size":len(reference), "local_control_sha256":expected, "external_sha256":observed}

if __name__ == "__main__":
    print(json.dumps(check(Path(sys.argv[1]), Path(sys.argv[2])), sort_keys=True))
