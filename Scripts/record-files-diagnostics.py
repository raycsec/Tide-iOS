#!/usr/bin/env python3
"""Retain bounded synthetic UI evidence from the first native navigation failure."""
from pathlib import Path
import sys


def extract(lines, limit=28_000):
    captured = []
    length = 0
    active = False
    for raw in lines:
        s = raw.strip()
        if not active:
            if not s.startswith("TIDEFILES ") or not any(k in s for k in
                    ["missing-", "did-not-open-", "absent-in-", "disabled-", "not-hittable-",
                     "no-verified-local-root", "no-container", "ambiguous-"]):
                continue
            active = True
        elif s.startswith(("Test Case ", "/Users/runner/", "Query chain:", "t = ")):
            break
        if length >= limit:
            break
        line = raw.rstrip("\r\n")[:limit-length]
        captured.append(line)
        length += len(line) + 1
    return "\n".join(captured)


if __name__ == "__main__":
    src, dest = map(Path, sys.argv[1:])
    with src.open(errors="replace") as f:
        out = extract(f)
    if out:
        dest.write_text(out+"\n")
