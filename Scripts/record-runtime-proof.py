#!/usr/bin/env python3
"""Check exact simulator runtime/UDID and original case counts; never simulate these receipts."""
from __future__ import annotations
import json
from pathlib import Path
import subprocess
import sys
from uuid import UUID

RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-27-3"
PHONE = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
VERSION, BUILD = "27.3", "24C64"
GROUPS = {"ExternalFiles": 2, "ExportShelf": 1, "OriginalFiles": 1,
          "DocumentOpen": 1, "Legacy": 2, "ExportFiles": 1}
SETUP = {"ExternalFiles-Publish": 1, "DocumentOpen-Publish": 1}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def booted(device, runtime_data, device_data):
    uid = str(UUID(device))
    runtimes = [r for r in runtime_data["runtimes"] if r.get("identifier") == RUNTIME]
    require(len(runtimes) == 1 and runtimes[0].get("version") == VERSION
            and runtimes[0].get("buildversion") == BUILD and runtimes[0].get("isAvailable") is True,
            "Incorrect, ambiguous or unavailable runtime")
    devices = [d for d in device_data["devices"].get(RUNTIME, []) if d.get("udid", "").lower() == uid]
    require(len(devices) == 1 and devices[0].get("state") == "Booted" and devices[0].get("isAvailable") is True
            and devices[0].get("deviceTypeIdentifier") == PHONE, "Device did not boot on the admitted runtime")
    return {"simulatorUDID": uid, "runtimeID": RUNTIME, "osVersion": VERSION, "osBuild": BUILD, "phoneType": PHONE}


def result(label, receipt, report):
    n = (GROUPS | SETUP)[label]
    require(report.get("totalTestCount") == n and report.get("passedTests") == n
            and report.get("result") == "Passed" and report.get("failedTests") == 0
            and report.get("skippedTests") == 0 and report.get("expectedFailures") == 0,
            "Missing, failed or skipped original native case for " + label)
    configs = report.get("devicesAndConfigurations", [])
    require(len(configs) == 1, "Multiple or missing real test destinations")
    c = configs[0]; d = c.get("device", {})
    require(c.get("passedTests") == n and c.get("failedTests") == 0 and c.get("skippedTests") == 0
            and c.get("expectedFailures") == 0, "Inconsistent native case results")
    require(d.get("platform") == "iOS Simulator" and d.get("architecture") == "arm64"
            and d.get("osVersion") == VERSION and d.get("osBuildNumber") == BUILD
            and d.get("deviceId", "").lower() == receipt["simulatorUDID"], "Native result is not the exact admitted device")
    return {"group": label, "simulatorUDID": receipt["simulatorUDID"], "osVersion": VERSION, "osBuild": BUILD,
            "passed": n, "skipped": 0, "failed": 0}


def aggregate(proofs):
    require(len(proofs) == len(GROUPS) + len(SETUP), "Unexpected result count")
    by_name = {p["group"]: p for p in proofs}
    require(by_name.keys() == (GROUPS | SETUP).keys(), "Missing original or fixture group")
    for name, expected in (GROUPS | SETUP).items():
        p = by_name[name]
        require(p["passed"] == expected and p["skipped"] == p["failed"] == 0
                and p["osVersion"] == VERSION and p["osBuild"] == BUILD, "Group proof invalid")
    ids = {name: by_name[name]["simulatorUDID"] for name in GROUPS}
    require(len(set(ids.values())) == len(ids), "Files/registration state reused across native groups")
    for group in SETUP:
        require(by_name[group]["simulatorUDID"] == ids[group.removesuffix("-Publish")], "External fixture not on corresponding device")
    return {"osVersion": VERSION, "osBuild": BUILD, "architecture": "arm64", "nativePass": sum(GROUPS.values()),
            "nativeFail": 0, "nativeSkip": 0, "separateSetupPass": len(SETUP), "freshDeviceCount": len(ids)}


def output(path, obj):
    path.write_text(json.dumps(obj, indent=2) + "\n")
    print(json.dumps(obj))


def main(argv):
    root = Path("out/record-import")
    mode = argv[1]
    if mode == "boot":
        label, uid = argv[2:]
        def fetch(kind):
            return json.loads(subprocess.check_output(["xcrun", "simctl", "list", kind, "-j"], timeout=40))
        output(root / (label + "-boot.json"), booted(uid, fetch("runtimes"), fetch("devices")))
    elif mode == "result":
        label, group = argv[2:]
        require(label in GROUPS | SETUP and group in GROUPS, "Unexpected test group")
        receipt = json.loads((root / (group + "-boot.json")).read_text())
        raw = subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", "summary",
                                       "--path", "build/record-import/" + label + ".xcresult"], timeout=120)
        report = json.loads(raw)
        # Keep actual counts on a failure, without a success receipt.
        summary = {k: report.get(k) for k in ("result","totalTestCount","passedTests","failedTests","skippedTests")}
        output(root / (label + "-summary.json"), summary)
        output(root / (label + "-proof.json"), result(label, receipt, report))
    elif mode == "aggregate":
        output(root / "exact-acceptance.json", aggregate([json.loads(p.read_text()) for p in root.glob("*-proof.json")]))
    else:
        raise ValueError("Unknown operation")


if __name__ == "__main__":
    main(sys.argv)
