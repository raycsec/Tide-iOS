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
OWNED = {"OwnedLocal": 1}  # Separate feature proof, never counted among the eight original cases.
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
    # sources of identity are used, with no host environment overrides.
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


def canonical_id(raw):
    # Use UUID equality for evidence, never serialize this value into tool argv.
    require(isinstance(raw, str) and re.fullmatch(
        r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", raw),
        "Expected one canonical-form UUID from CoreSimulator")
    return str(UUID(raw))


def create_device(root, group, *, call=simctl):
    require(group in (GROUPS | OWNED), "Unknown group")
    ctx = context()
    runtime = admitted(root, ctx)["identifier"]
    path = root / (group + "-created.json")
    require(not path.exists(), "This group already has a created device")
    name = f"TideImport-{ctx['runID']}-{ctx['attempt']}-{group}"
    raw = call(["create", name, PHONE, runtime], timeout=90, stage="create")
    uid = canonical_id(raw)
    write_record(path, {**ctx, "group": group, "simulatorUDID": uid, "name": name,
                        "requestedType": PHONE, "requestedRuntime": runtime, "commandUDID": raw}, exclusive=True)
    return raw


def created_device(root, group, device):
    require(group in (GROUPS | OWNED), "Unknown group")
    ctx = context()
    registration = admitted(root, ctx)
    uid = canonical_id(device)
    created = json.loads((root / (group + "-created.json")).read_text())
    raw = created.get("commandUDID")
    require(canonical_id(raw) == uid, "Original simulator destination differs from created identity")
    require(created == {**ctx, "group": group, "simulatorUDID": uid,
                        "name": f"TideImport-{ctx['runID']}-{ctx['attempt']}-{group}",
                        "requestedType": PHONE, "requestedRuntime": registration["identifier"], "commandUDID": raw},
            "Creation identity, run or destination mismatch")
    return created


def boot_record(created):
    # Bootstatus is a real launch witness, NOT an OS identity or XCTest pass.
    return {**created, "bootstatusCompleted": True, "evidence": "explicit-create-and-bootstatus",
            "destinationVerification": "pending-xcresult"}


def prove_boot(root, group, device, *, call=simctl):
    created = created_device(root, group, device)
    uid = created["simulatorUDID"]
    require(device == created["commandUDID"], "Simulator destination spelling changed after creation")
    receipt_file = root / (group + "-boot.json")
    progress_file = root / (group + "-boot-stage.json")
    require(not receipt_file.exists() and not progress_file.exists(), "Previous launch for this group")
    progress = {**context(), "group": group, "simulatorUDID": uid, "stage": "bootstatus",
                "bootstatusCompleted": False, "destinationVerification": "pending-xcresult"}
    write_record(progress_file, progress, exclusive=True)
    try:
        call(["bootstatus", device, "-b"], timeout=240, stage="bootstatus", stream=True)
        progress.update(stage="bootstatus-complete", bootstatusCompleted=True)
        receipt = boot_record(created)
        write_record(receipt_file, receipt, exclusive=True)
        print(json.dumps(receipt))
    except (OSError, ValueError) as exc:
        progress["stage"] = "blocked:" + type(exc).__name__
        raise
    finally:
        write_record(progress_file, progress)


def checked_launch(root, label, group):
    require(label in GROUPS | SETUP | OWNED and group == label.removesuffix("-Publish"), "Unexpected test group")
    receipt = json.loads((root / (group + "-boot.json")).read_text())
    created = created_device(root, group, receipt["simulatorUDID"])
    require(receipt == boot_record(created), "Missing the exact current bootstatus witness")
    return receipt


def result(label, receipt, report):
    n = (GROUPS | SETUP | OWNED)[label]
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
    return {"group": label, "simulatorUDID": d["deviceId"].lower(), "osVersion": d["osVersion"],
            "osBuild": d["osBuildNumber"], "architecture": d["architecture"], "platform": d["platform"],
            "evidence": "xcresulttool-test-results-summary", "passed": c["passedTests"],
            "skipped": c["skippedTests"], "failed": c["failedTests"]}


def aggregate(proofs):
    require(len(proofs) == len(GROUPS) + len(SETUP), "Unexpected result count")
    by_name = {p["group"]: p for p in proofs}
    require(by_name.keys() == (GROUPS | SETUP).keys(), "Missing original or fixture group")
    for name, expected in (GROUPS | SETUP).items():
        p = by_name[name]
        require(p["passed"] == expected and p["skipped"] == p["failed"] == 0
                and p["osVersion"] == VERSION and p["osBuild"] == BUILD and p["architecture"] == "arm64"
                and p["platform"] == "iOS Simulator" and p["evidence"] == "xcresulttool-test-results-summary",
                "Group proof invalid")
    ids = {name: by_name[name]["simulatorUDID"] for name in GROUPS}
    require(len(set(ids.values())) == len(ids), "Files/registration state reused across native groups")
    for group in SETUP:
        require(by_name[group]["simulatorUDID"] == ids[group.removesuffix("-Publish")], "External fixture not on corresponding device")
    return {"osVersion": VERSION, "osBuild": BUILD, "architecture": "arm64", "nativePass": sum(GROUPS.values()),
            "nativeFail": 0, "nativeSkip": 0, "separateSetupPass": len(SETUP), "freshDeviceCount": len(ids)}


def control_report(summary, receipt, named_log, exit_code):
    # A cross-process visibility observation cannot import or release. Return
    # even a failed result's exact destination, but never call wrong-target
    # or missing diagnostics a demonstration of a provider problem.
    conf = summary.get("devicesAndConfigurations", [])
    require(len(conf) == 1, "Ambiguous diagnostic target")
    d = conf[0].get("device", {})
    require((d.get("platform"), d.get("architecture"), d.get("osVersion"), d.get("osBuildNumber")) ==
            ("iOS Simulator", "arm64", VERSION, BUILD) and canonical_id(d.get("deviceId")) == receipt["simulatorUDID"],
            "Independent Files diagnostic did not run on the failed target")
    require(summary.get("totalTestCount") == 1, "Missing independent diagnostic case")
    visible = (exit_code == 0 and summary.get("result") == "Passed" and summary.get("passedTests") == 1 and
               summary.get("failedTests") == summary.get("skippedTests") == 0 and summary.get("expectedFailures") == 0 and
               any(re.fullmatch(r"Test Case '-\[TideViewerTests\.RecordImportControls testStandaloneFilesSeesSameOwnedBackup\]' passed \([0-9.]+ seconds\)\.", line)
                   for line in named_log.splitlines()) and
               "TIDEFILES cross-process-only same-owned-document-visible; not-imported" in named_log.splitlines())
    return {"comparison": "same-original-files-device", "simulatorUDID": receipt["simulatorUDID"],
            "osVersion": VERSION, "osBuild": BUILD, "architecture": "arm64", "systemFilesRowVisible": visible,
            "conclusion": "observed-in-standalone-files" if visible else "not-demonstrated",
            "originalProductPass": False, "importAttempted": False}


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
        receipt = checked_launch(root, label, group)
        proof_path = root / (label + ("-feature.json" if label in OWNED else "-proof.json"))
        require(not proof_path.exists(), "Duplicate XCTest proof")
        raw = subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", "summary",
                                       "--path", "build/record-import/" + label + ".xcresult"], timeout=120)
        report = json.loads(raw)
        # Keep actual counts on a failure, without a success receipt.
        summary = {k: report.get(k) for k in ("result","totalTestCount","passedTests","failedTests","skippedTests")}
        summary["devicesAndConfigurations"] = [
            {k: c.get("device", {}).get(k) for k in ("deviceId", "osVersion", "osBuildNumber", "architecture", "platform")}
            for c in report.get("devicesAndConfigurations", [])]
        output(root / (label + "-summary.json"), summary)
        write_record(proof_path, {**context(), **result(label, receipt, report)}, exclusive=True)
    elif mode == "control":
        receipt = checked_launch(root, "OriginalFiles", "OriginalFiles")
        raw = subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", "summary",
                                       "--path", "build/record-import/IndependentFiles.xcresult"], timeout=120)
        output(root/"IndependentFiles-comparison.json", {**context(), **control_report(json.loads(raw), receipt,
               (root/"IndependentFiles.txt").read_text(), int(argv[2]))})
    elif mode == "owned":
        # Deliberately outside the original proof glob. No release receipts
        # are generated by the feature verification alone.
        ctx = context()
        receipt = checked_launch(root, "OwnedLocal", "OwnedLocal")
        p = json.loads((root / "OwnedLocal-feature.json").read_text())
        require(all(p.get(k) == v for k, v in ctx.items()) and
                p.get("simulatorUDID") == receipt["simulatorUDID"] and p.get("group") == "OwnedLocal" and
                p.get("evidence") == "xcresulttool-test-results-summary" and p.get("osVersion") == VERSION and
                p.get("osBuild") == BUILD and p.get("platform") == "iOS Simulator" and p.get("architecture") == "arm64" and
                (p.get("passed"), p.get("failed"), p.get("skipped")) == (1, 0, 0), "Missing actual owned-file native pass")
        transcript = (root/"OwnedLocal.txt").read_text()
        lines = [line.strip() for line in transcript.splitlines()]
        named = [line for line in lines if re.fullmatch(
            r"Test Case '-\[TideViewerTests\.RecordImportControls testOwnedRootBrowseGenuineExport\]' passed \([0-9.]+ seconds\)\.", line)]
        require(len(named) == 1, "Missing unique named Apple XCTest pass")
        before = json.loads((root/"OwnedLocal-before.json").read_text())
        after = json.loads((root/"OwnedLocal-after.json").read_text())
        require(before == after and set(before) == {"root", "nested"} and
                before["root"]["count"] == 1 and before["nested"]["count"] == 3 and
                before["root"]["sha256"] != before["nested"]["sha256"], "Owned originals not independently preserved")
        exported = json.loads((root/"OwnedLocal-export.json").read_text())
        require(exported.get("source") == "Tide record export UI" and exported.get("headerAndChecksumVerified") is True and
                exported.get("syntheticRows") == 2, "Genuine export not proven")
        output(root/"owned-feature-acceptance.json", {**ctx, "ownedRoute": "passed", "nativePass": 1,
               "sourceBytesPreserved": True, "simulatorUDID": p["simulatorUDID"], "originalFilesCasesProven": 0})
    elif mode == "aggregate":
        proofs = [json.loads(p.read_text()) for p in root.glob("*-proof.json")]
        ctx = context()
        for proof in proofs:
            require(all(proof.get(k) == v for k, v in ctx.items()), "Stale XCResult proof")
            launch = checked_launch(root, proof["group"], proof["group"].removesuffix("-Publish"))
            require(launch["simulatorUDID"] == proof["simulatorUDID"], "Result/launch destination mismatch")
        original = aggregate(proofs)
        owned = json.loads((root / "owned-feature-acceptance.json").read_text())
        require(all(owned.get(k) == v for k,v in ctx.items()) and owned.get("ownedRoute") == "passed" and
                owned.get("originalFilesCasesProven") == 0 and owned.get("nativePass") == 1 and
                owned.get("sourceBytesPreserved") is True and
                canonical_id(owned["simulatorUDID"]) not in {canonical_id(p["simulatorUDID"]) for p in proofs},
                "Owned feature absent, reused destination, or mixed with original gates")
        output(root / "exact-acceptance.json", {**ctx, **original, "additionalOwnedFeaturePass": 1})
    else:
        raise ValueError("Unknown operation")


if __name__ == "__main__":
    main(sys.argv)
