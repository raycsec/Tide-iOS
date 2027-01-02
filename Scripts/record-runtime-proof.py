#!/usr/bin/env python3
"""Check exact simulator runtime/UDID and original case counts; never simulate these receipts."""
from __future__ import annotations
import json
import os
import re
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


def context():
    run, attempt, sha = (os.environ.get(k, "") for k in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "GITHUB_SHA"))
    require(re.fullmatch(r"[1-9]\d*", run) and attempt == "1" and re.fullmatch(r"[0-9a-f]{40}", sha),
            "Invalid run context")
    return {"runID": run, "attempt": attempt, "source": sha}


def admitted(root, ctx):
    admission = json.loads((root / "runtime-admission.json").read_text())
    require(all(admission.get(k) == v for k, v in ctx.items()) and admission.get("result") == "runtime-registered",
            "No same-run admission")
    reg = admission.get("observedRuntime", {})
    require(reg.get("isAvailable") is True and reg.get("identifier") == RUNTIME and
            reg.get("version") == VERSION and reg.get("buildversion") == BUILD and
            admission.get("phoneType") == PHONE and admission.get("architecture") == "arm64",
            "Registration did not observe the exact phone runtime")
    return reg


def simctl(args, *, timeout, stage, stream=False):
    # Never set device identity from the host environment. Only named, nonsecret
    # keys are queried, and diagnostic errors do not copy environment dumps.
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("SIMCTL_CHILD_", "SIMULATOR_"))}
    try:
        r = subprocess.run(["xcrun", "simctl", *args], stdin=subprocess.DEVNULL,
                           stdout=None if stream else subprocess.PIPE, stderr=None,
                           text=True, encoding="utf-8", errors="strict", env=env, timeout=timeout)
    except subprocess.TimeoutExpired as e:
        raise ValueError(f"{stage}: timed out after {timeout}s") from e
    require(r.returncode == 0, f"{stage}: nonzero exit {r.returncode}")
    return "" if stream else r.stdout.strip()


def write_record(path, value, *, exclusive=False):
    # Same job, serial groups; a stale prior attempt cannot be counted as this one.
    with path.open("x" if exclusive else "w", encoding="utf-8") as out:
        json.dump(value, out, indent=2)
        out.write("\n")


def create_device(root, group, *, call=simctl):
    require(group in GROUPS, "Unknown group")
    ctx = context()
    runtime = admitted(root, ctx)["identifier"]
    path = root / (group + "-created.json")
    require(not path.exists(), "This group already has a created device")
    name = f"TideImport-{ctx['runID']}-{ctx['attempt']}-{group}"
    uid = str(UUID(call(["create", name, PHONE, runtime], timeout=90, stage="create")))
    write_record(path, {**ctx, "group": group, "simulatorUDID": uid, "name": name,
                        "requestedType": PHONE, "requestedRuntime": runtime}, exclusive=True)
    return uid


def prove_boot(root, group, device, *, call=simctl):
    require(group in GROUPS, "Unknown group")
    ctx = context()
    registration = admitted(root, ctx)
    uid = str(UUID(device))
    created = json.loads((root / (group + "-created.json")).read_text())
    require(created == {**ctx, "group": group, "simulatorUDID": uid,
                        "name": f"TideImport-{ctx['runID']}-{ctx['attempt']}-{group}",
                        "requestedType": PHONE, "requestedRuntime": registration["identifier"]},
            "Creation identity, run or destination mismatch")
    receipt_file = root / (group + "-boot.json")
    progress_file = root / (group + "-boot-stage.json")
    require(not receipt_file.exists() and not progress_file.exists(), "Previous probe for this group")
    progress = {**ctx, "group": group, "simulatorUDID": uid, "bootstatusCompleted": False,
                "verifiedFields": [], "result": "not-yet-verified", "stage": "bootstatus"}
    write_record(progress_file, progress, exclusive=True)
    try:
        call(["bootstatus", uid, "-b"], timeout=240, stage="bootstatus", stream=True)
        progress["bootstatusCompleted"] = True
        values = {}
        # Each command addresses this exact created UUID. Missing/timeout/wrong
        # build is a BLOCK, never a substitute SDK/host/"booted" alias or retry.
        for key, expected in (("SIMULATOR_UDID", uid), ("SIMULATOR_DEVICE_NAME", created["name"]),
                              ("SIMULATOR_RUNTIME_VERSION", registration["version"]),
                              ("SIMULATOR_RUNTIME_BUILD_VERSION", registration["buildversion"])):
            progress["stage"] = "getenv:" + key
            write_record(progress_file, progress)
            observed = call(["getenv", uid, key], timeout=45, stage=progress["stage"])
            require(bool(observed), "Target did not report " + key)
            if key == "SIMULATOR_UDID":
                observed = str(UUID(observed))
            require(observed == expected, "Incorrect target " + key)
            values[key] = observed
            progress["verifiedFields"].append(key)
        receipt = {**ctx, "group": group, "simulatorUDID": values["SIMULATOR_UDID"],
                   "runtimeID": registration["identifier"], "phoneType": created["requestedType"],
                   "osVersion": values["SIMULATOR_RUNTIME_VERSION"],
                   "osBuild": values["SIMULATOR_RUNTIME_BUILD_VERSION"],
                   "deviceName": values["SIMULATOR_DEVICE_NAME"], "evidence": "target-getenv-after-bootstatus"}
        write_record(receipt_file, receipt, exclusive=True)
        progress.update(stage="target-identity-verified", result="verified")
        print(json.dumps(receipt))
    except (OSError, ValueError) as exc:
        progress["result"] = "blocked:" + type(exc).__name__
        raise
    finally:
        write_record(progress_file, progress)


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
    if mode == "create":
        # The shell consumes just this UUID, not a human-readable status line.
        print(create_device(root, argv[2]))
    elif mode == "boot":
        prove_boot(root, argv[2], argv[3])
    elif mode == "result":
        label, group = argv[2:]
        require(label in GROUPS | SETUP and group in GROUPS, "Unexpected test group")
        receipt = json.loads((root / (group + "-boot.json")).read_text())
        require(receipt.get("evidence") == "target-getenv-after-bootstatus" and
                receipt.get("group") == group and receipt.get("osVersion") == VERSION and
                receipt.get("osBuild") == BUILD and
                all(receipt.get(k) == v for k, v in context().items()), "Missing current targeted boot proof")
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
