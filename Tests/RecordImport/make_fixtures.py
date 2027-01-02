"""Write synthetic v1 fixtures only into a newly provisioned simulator app Documents."""
import argparse
import hashlib
import json
from pathlib import Path
import struct


def archive(*, start=0, count=2):
    frames = bytearray(b"Tide-Records/1\n")
    for i in range(start, start + count):
        # Codable associated value representation; default Date is seconds since 2001.
        rows = {"history": {"_0": {"source": f"https://example.org/tide-backup-test/{i}",
                "title": f"Synthetic history {i}", "site": "网页", "summary": "a" * 67500,
                "date": 780000000 + i, "favorite": i == 0}}}
        raw = json.dumps(rows, ensure_ascii=False, separators=(",", ":")).encode()
        frames.extend(struct.pack(">I", len(raw)) + raw)
    return bytes(frames) + hashlib.sha256(frames).digest()


def create(documents):
    assert documents.is_dir() and documents.name == "Documents"
    folder = documents / "记录备份"
    folder.mkdir(exist_ok=True)
    data = archive()
    for name, body in (("TidePickerValid.tidebackup", data), ("TidePickerBad.tidebackup", data[:-1] + bytes([data[-1] ^ 1])),
                       ("TidePickerWrong.txt", data), ("TidePickerEmpty.tidebackup", b"")):
        path = folder / name
        with path.open("xb") as f:
            f.write(body)
        path.chmod(0o444)
    print("Synthetic read-only two-history v1 backup:", len(data), "bytes")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("documents", type=Path)
    create(parser.parse_args().documents)
