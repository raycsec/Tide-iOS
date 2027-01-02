#!/usr/bin/env python3
"""Admit only the final iOS 27.3 phone runtime, on the authorized disposable runner.

No external service credentials, paid labels, image caching, firmware, broad disk
cleanup or SDK uploads. The only network-capable command is Xcode's official
platform download. See Tests/RecordImport/acceptance-notes.md.
"""
from __future__ import annotations

import json
import os
import platform
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

VERSION = "27.3"
BUILD = "24C64"
XCODE_BUILD = "27C47"
RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-27-3"
PHONE = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
GIB = 1024**3
DOWNLOAD_FLOOR = 40 * GIB
TEST_FLOOR = 12 * GIB
BRANCH = "verify/tide74-ios273-owned-first"
class Blocked(Exception):
    """Only source-defined reasons are emitted, not paths or environment dumps."""


def checked_host(env, system, arch):
    expected = {"GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted",
                "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64", "GITHUB_REPOSITORY": "raycsec/Tide-iOS",
                "GITHUB_REF_NAME": BRANCH, "GITHUB_EVENT_NAME": "push", "GITHUB_RUN_ATTEMPT": "1"}
    if (system, arch) != ("Darwin", "arm64") or any(env.get(k) != v for k, v in expected.items()):
        raise Blocked("not-the-approved-disposable-runner")
    # Independently check the event file as well as the workflow's public-repo gate.
    event = json.loads(Path(env["GITHUB_EVENT_PATH"]).read_text())
    repo = event.get("repository", {})
    if repo.get("private") is not False or repo.get("full_name") != expected["GITHUB_REPOSITORY"]:
        raise Blocked("not-the-approved-public-repository")


def installed(inventory):
    matches = [r for r in inventory["runtimes"] if r.get("identifier") == RUNTIME]
    if not matches:
        return False
    if (len(matches) != 1 or matches[0].get("buildversion") != BUILD or matches[0].get("version") != VERSION
            or matches[0].get("isAvailable") is not True):
        raise Blocked("wrong-build-or-unavailable-do-not-reinstall")
    return True


def resources(work, tmp):
    # APFS volumes can share storage. Never add these values together.
    paths = {"workspace": work, "runnerTemp": tmp, "library": Path("/Library/Developer"),
             "homeLibrary": Path.home() / "Library"}
    return {k: shutil.disk_usage(v).free for k, v in paths.items()}


def require_space(free, floor):
    if min(free.values()) < floor:
        raise Blocked("insufficient-measured-free-space")


def tool(args, *, timeout=40):
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise Blocked("tool-timeout:" + args[0]) from None
    if r.returncode != 0:
        raise Blocked("tool-failed:" + args[0])
    return r.stdout.strip()


def error_kind(tail):
    # Preserve useful Apple diagnostics, not a URL, credentials or host path.
    msg = tail.lower()
    for name, needles in (("out-of-space", ("no space left", "not enough disk", "insufficient disk")),
                          ("unsupported-option", ("invalid option", "unknown option", "unrecognized option")),
                          ("no-runtime-offer", ("not available", "not supported", "no available",
                                                "does not exist", "no matching")),
                          ("download-error", ("could not download", "failed to download", "network connection")),
                          ("permission", ("not permitted", "permission denied", "not authorized")),
                          ("verification", ("signature", "verification failed", "failed to verify"))):
        if any(needle in msg for needle in needles):
            return name
    return "unspecified"


def bounded(args, stage, ceiling, space, *, clock=time.monotonic, poll=2):
    # One child tree only. Don't signal other tasks or the system simulator service.
    end = clock() + ceiling
    with tempfile.TemporaryFile() as log:
        proc = subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            while proc.poll() is None:
                require_space(space(), TEST_FLOOR)
                remaining = end - clock()
                if remaining <= 0:
                    raise Blocked(stage + "-timeout")
                try:
                    proc.wait(timeout=min(poll, remaining))
                except subprocess.TimeoutExpired:
                    pass
            if proc.returncode:
                log.seek(max(0, log.seek(0, os.SEEK_END) - 16_384))
                kind = error_kind(log.read(16_384).decode(errors="replace"))
                raise Blocked(f"{stage}-exit-{proc.returncode}:{kind}")
        finally:
            if proc.poll() is None:
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.killpg(proc.pid, sig)
                    except ProcessLookupError:
                        break
                    try:
                        proc.wait(timeout=4)
                        break
                    except subprocess.TimeoutExpired:
                        continue


def choose_dmg(folder):
    # Xcode is the only writer under this newly created 0700 directory.
    candidates = list(folder.rglob("*.dmg"))
    if len(candidates) != 1:
        raise Blocked("expected-one-official-runtime-dmg")
    p = candidates[0]
    if p.is_symlink() or not p.is_file() or p.resolve() != p or not 0 < p.stat().st_size < 12 * GIB:
        raise Blocked("unexpected-runtime-export")
    return p


def provision(report, tmp, space, inventory, run):
    report["alreadyInstalled"] = installed(inventory())
    floor = TEST_FLOOR if report["alreadyInstalled"] else DOWNLOAD_FLOOR
    report.update(freeBytesBefore=space(), requiredFreeBytes=floor, downloadAttempts=0, importAttempts=0)
    require_space(report["freeBytesBefore"], floor)
    if not report["alreadyInstalled"]:
        # No archive is kept on disk after the single approved attempt.
        with tempfile.TemporaryDirectory(prefix="TideRuntime273-", dir=tmp) as root:
            folder = Path(root).resolve()
            report.update(stage="download", downloadAttempts=1)
            run(["xcodebuild", "-downloadPlatform", "iOS", "-buildVersion", VERSION,
                 "-architectureVariant", "arm64", "-exportPath", str(folder)], "download", 24*60, space)
            if not installed(inventory()):
                dmg = choose_dmg(folder)
                report.update(stage="import", importAttempts=1, exportedBytes=dmg.stat().st_size)
                run(["xcodebuild", "-importPlatform", str(dmg)], "import", 12*60, space)
    # One bounded registration observation, never a second install or download.
    for i in range(6):
        observed = inventory()
        if installed(observed):
            entry = next(r for r in observed["runtimes"] if r.get("identifier") == RUNTIME)
            # Keep only Apple's returned identity, not bundle paths or the system inventory.
            report["observedRuntime"] = {k: entry[k] for k in ("identifier", "version", "buildversion", "isAvailable")}
            break
        if i < 5:
            time.sleep(2)
    else:
        raise Blocked("final-runtime-did-not-register")
    report["freeBytesAfter"] = space()
    require_space(report["freeBytesAfter"], TEST_FLOOR)


def main(check_host=checked_host):
    check_host(os.environ, platform.system(), platform.machine())
    work = Path.cwd()
    report_file = work / "out/record-import/runtime-admission.json"
    report_file.parent.mkdir(parents=True, exist_ok=True)
    report = {"runID": os.environ["GITHUB_RUN_ID"], "attempt": os.environ["GITHUB_RUN_ATTEMPT"],
              "source": os.environ["GITHUB_SHA"], "runtimeID": RUNTIME, "expectedOS": VERSION, "expectedBuild": BUILD, "phoneType": PHONE,
              "downloadAttempts": 0, "importAttempts": 0, "stage": "host", "result": "blocked"}
    try:
        xcode = tool(["xcodebuild", "-version"])
        sdk = tool(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"])
        report.update(xcode=xcode, simulatorSDK=sdk, architecture=platform.machine(),
                      physicalCores=int(tool(["sysctl", "-n", "hw.physicalcpu"])),
                      memoryBytes=int(tool(["sysctl", "-n", "hw.memsize"])))
        if xcode.splitlines() != ["Xcode " + VERSION, "Build version " + XCODE_BUILD] or sdk != VERSION:
            raise Blocked("xcode-or-sdk-does-not-match")
        types = json.loads(tool(["xcrun", "simctl", "list", "devicetypes", "-j"]))["devicetypes"]
        if not any(t.get("identifier") == PHONE for t in types):
            raise Blocked("required-phone-device-type-unavailable")
        report["stage"] = "runtime-inventory"
        tmp = Path(os.environ["RUNNER_TEMP"])
        inventory = lambda: json.loads(tool(["xcrun", "simctl", "list", "runtimes", "-j"]))
        provision(report, tmp, lambda: resources(work, tmp), inventory, bounded)
        report.update(stage="provisioned-not-yet-booted", result="runtime-registered")
        return 0
    except Blocked as err:
        report["reason"] = str(err)
    except (OSError, ValueError, KeyError) as err:
        report["reason"] = "inspection-error:" + type(err).__name__
    finally:
        report_file.write_text(json.dumps(report, indent=2) + "\n")
        print(json.dumps(report))
    return 1


if __name__ == "__main__":
    sys.exit(main())
