#!/usr/bin/env python3
"""Bound a real required command on this disposable simulator, never an identity probe."""
from __future__ import annotations

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

# Independent of the outer 118-min suite cutoff. No retries, escalation, host
# simulator service restart, or fallback to a different simulator/runtime.
CEILINGS = {"compile": 24*60, "source-build": 10*60, "fixture-publish": 15*60,
            "product-tests": 30*60, "install": 240, "get_app_container": 120,
            "launch": 120, "privacy": 120, "stage-logs": 25, "shutdown": 45, "delete": 45}


def invoke(args, limit, observe, *, grace=3):
    begin = time.monotonic()
    observe("started", None, None)
    try:
        proc = subprocess.Popen(args, start_new_session=True)
    except OSError as exc:
        observe("launch-error", None, type(exc).__name__)
        return 127

    def elapsed():
        return round((time.monotonic()-begin)*1000)

    try:
        rc = proc.wait(timeout=limit)
        observe("exit", elapsed(), rc)
        return rc if rc >= 0 else 128-rc
    except subprocess.TimeoutExpired:
        observe("timeout", elapsed(), None)
        return 124
    finally:
        if proc.poll() is None:
            # Stop only this direct process group. Preserve the CoreSimulator
            # service. Children can ignore TERM even if their leader exits.
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(timeout=grace)
                except subprocess.TimeoutExpired:
                    pass
                try: os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError: pass
            except ProcessLookupError:
                pass
            proc.wait()


def main(argv):
    stage, group, *command = argv
    if stage not in CEILINGS or not command:
        raise ValueError("Unknown native operation")
    path = Path("out/record-import/native-operations.jsonl")
    # Record only fixed operations, timings and group, never argv, paths,
    # environment, possibly sensitive debug logs or pseudo-pass statuses.
    def record(state, elapsed, detail):
        with path.open("a") as f:
            print(json.dumps({"stage": stage, "group": group, "state": state, "elapsedMs": elapsed,
                              "detail": detail, "limitSeconds": CEILINGS[stage]}), file=f)
        if state in ("launch-error", "timeout"):
            print(f"{group}/{stage}: {state}; no native acceptance inferred", file=sys.stderr)
    return invoke(command, CEILINGS[stage], record)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
