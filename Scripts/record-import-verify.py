"""Read back the real export in the disposable UI-test simulator, never user data."""
import hashlib
import json
from pathlib import Path
import struct
import sys


def verify(path):
    if path.name != "拾流记录.tidebackup" or path.parent.name != "记录备份":
        raise ValueError("unexpected export filename or directory")
    if not path.is_file() or path.is_symlink() or path.stat().st_size > 64 * 1024 * 1024:
        raise ValueError("no ordinary bounded export")
    blob = path.read_bytes()
    header = b"Tide-Records/1\n"
    body, seal = blob[:-32], blob[-32:]
    if not body.startswith(header) or hashlib.sha256(body).digest() != seal:
        raise ValueError("invalid export header or checksum")
    rows, offset = [], len(header)
    while offset < len(body):
        if offset + 4 > len(body):
            raise ValueError("truncated frame")
        length, = struct.unpack_from(">I", body, offset)
        offset += 4
        if not 0 < length <= len(body) - offset:
            raise ValueError("invalid frame length")
        row = json.loads(body[offset:offset + length])
        rows.append(row["history"]["_0"])
        offset += length
    expected = {(f"https://example.org/tide-backup-test/{i}", f"Synthetic history {i}") for i in range(2)}
    if len(rows) != 2 or {(r["source"], r["title"]) for r in rows} != expected:
        raise ValueError("exported rows do not match pristine simulator's synthetic fixture")
    return {"file": path.name, "bytes": len(blob), "sha256": hashlib.sha256(blob).hexdigest(),
            "source": "Tide record export UI", "headerAndChecksumVerified": True, "syntheticRows": len(rows)}


if __name__ == "__main__":
    result = verify(Path(sys.argv[1]))
    Path(sys.argv[2]).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    print("Verified real app export:", result["bytes"], "bytes,", result["syntheticRows"], "records")
