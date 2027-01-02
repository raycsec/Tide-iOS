"""Seed and audit two same-named, distinct read-only documents on the new simulator."""
import argparse
import hashlib
import json
from pathlib import Path
import stat
from make_fixtures import archive

FILENAME = "TideOwned.tidebackup"
PATHS = {"root": ((FILENAME,), 50, 1),
         "nested": (("QA Documents", "二级目录", FILENAME), 60, 3)}

def check(docs, *, create=False):
    if docs.name != "Documents" or docs.is_symlink() or not docs.is_dir():
        raise ValueError("not a separate simulator Documents folder")
    out = {}
    for key, (parts, start, count) in PATHS.items():
        here = docs
        for part in parts[:-1]:
            here = here / part
            if create:
                here.mkdir(exist_ok=False)
            if here.is_symlink() or not here.is_dir():
                raise ValueError("missing or linked fixture folder")
        path = here / FILENAME
        expected = archive(start=start, count=count)
        if create:
            with path.open("xb") as f:
                f.write(expected)
            path.chmod(0o444)
        st = path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_mode & 0o222 or st.st_size != len(expected):
            raise ValueError("not the same ordinary read-only fixture")
        data = path.read_bytes()
        if data != expected:
            raise ValueError("changed owned fixture")
        out[key] = {"name": FILENAME, "count": count, "sha256": hashlib.sha256(data).hexdigest(),
                    "bytes": st.st_size, "mode": oct(stat.S_IMODE(st.st_mode)), "mtime_ns": st.st_mtime_ns}
    return out

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("documents", type=Path)
    parser.add_argument("--create", action="store_true")
    args = parser.parse_args()
    print(json.dumps(check(args.documents, create=args.create), sort_keys=True))
