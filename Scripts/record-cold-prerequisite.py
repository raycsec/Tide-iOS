#!/usr/bin/env python3
"""Fail the native suite early if its first Files entry could not be exercised.

Always run the first real product case, not a separate warm-up; keep the
original XCTest assertions and complete 8-case proof as the only release gate.
"""
import json
import re
from pathlib import Path
import sys

CASES = {
    "ExternalFiles": ("testCrossContainerCopyAndOpenInPlace", "Tide QA Backups", "TideExternalCopy"),
    "OriginalFiles": ("testOriginalPickerDiscardsPreviewWithoutWriting", "Tide/记录备份", "TidePickerValid"),
}


def inspect(label, text, published):
    method, crumb, stem = CASES[label]
    if label == "ExternalFiles" and not published:
        return {"stage": "external-fixture-unavailable", "status": "blocked", "productOutcome": "not-established"}
    testcase = re.compile(r"Test Case '.*(?:\.| )" + method + r"\]' (started\.|passed|failed)")
    phase = "not-started"
    for line in text.splitlines():
        observed = testcase.search(line)
        if observed:
            if observed.group(1) == "started.":
                if phase != "not-started":
                    break
                phase = "awaiting-file"
            else:
                break
            continue
        if phase == "awaiting-file":
            # Emitted only after the scoped, unique native file row is ready
            # for selection on the original first attempt (not after relaunch).
            if line.strip() == f"TIDEFILES first-verified-row {crumb} | {stem}":
                return {"stage": "native-file-visible", "status": "ready", "productOutcome": "not-established"}
            if line.strip().startswith("TIDEFILES ") and any(s in line for s in
                    ("missing-", "did-not-open-", "absent-in-", "disabled-", "not-hittable-", "ambiguous-")):
                break
    return {"stage": "first-file-not-proven", "status": "blocked", "productOutcome": "not-established"}


def main(argv):
    label, dirname = argv
    root = Path(dirname)
    text_path = root / (label + ".txt")
    text = text_path.read_text() if text_path.is_file() else ""
    # Created by a separate, successful byte-for-byte audit of the actual
    # export and all three read-only sources. Never take an app URL as proof.
    published = (root / (label + "-before.json")).is_file() and (root / (label + "-Publish-proof.json")).is_file()
    verdict = inspect(label, text, published)
    (root / (label + "-cold-entry.json")).write_text(json.dumps(verdict) + "\n")
    print(f"{label}: {verdict['stage']} (not a product pass)")
    return 0 if verdict["status"] == "ready" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
