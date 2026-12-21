"""Read one or more Tide ZIP/JSONL logs locally. Requires Python 3.9+."""
import argparse
from collections import Counter
import json
from pathlib import Path
import sys
import zipfile


def read_log(path):
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as archive:
            stream = archive.getinfo("events.jsonl")
            if stream.file_size > 128 * 1024 * 1024:
                raise ValueError("unexpected JSONL size")
            with archive.open(stream) as data:
                yield from decode(data)
    else:
        with path.open("rb") as data:
            yield from decode(data)


def decode(data):
    for number, line in enumerate(data, 1):
        if line.strip():
            event = json.loads(line)
            if not isinstance(event, dict) or event.get("schema") != 2 or not event.get("event_id"):
                raise ValueError(f"unsupported event at line {number}")
            yield event


def selected(logs, args):
    unique = {}
    for path in logs:
        for e in read_log(path):
            fields = e.get("fields", {})
            if args.trace and e.get("trace") != args.trace:
                continue
            if args.task and e.get("task") != args.task:
                continue
            if args.request and fields.get("request_id") != args.request:
                continue
            if args.problems and not e.get("problem"):
                continue
            unique.setdefault(e["event_id"], e)
    return sorted(unique.values(), key=lambda e: e["at"])


def describe(event):
    meta = event.get("fields", {})
    parts = [event["at"], event["event"]]
    for name in ("trace", "task", "attempt", "code", "bytes", "elapsed_ms", "report"):
        if name in event:
            parts.append(f"{name}={event[name]}")
    keys = ("request_id", "operation", "stage", "part", "method", "host", "route", "status",
            "range", "server.code", "server.message", "server.msg", "failure", "error.domain", "error.code",
            "error.message", "cause1.domain", "cause1.code", "reason", "backoff_ms", "ttfb_ms",
            "first.resolution", "images", "live", "video_versions", "signal", "at_source")
    for key in keys:
        if key in meta:
            value = json.dumps(meta[key], ensure_ascii=False)
            parts.append(f"{key}={value}")
    return " ".join(parts)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("logs", nargs="+", type=Path)
    for name in ("trace", "task", "request"):
        cli.add_argument("--" + name, help=f"only this {name} ID")
    cli.add_argument("--problems", action="store_true", help="only errors, retries and warnings")
    cli.add_argument("--json", action="store_true", help="preserve all technical fields as JSON Lines")
    args = cli.parse_args()
    try:
        rows = selected(args.logs, args)
        for event in rows:
            print(json.dumps(event, ensure_ascii=False, separators=(",", ":")) if args.json else describe(event))
        problems = Counter(r["event"] for r in rows if r.get("problem"))
        print(f"{len(rows)} events, {sum(problems.values())} diagnostics, {dict(problems)}", file=sys.stderr)
    except (OSError, ValueError, TypeError, KeyError, zipfile.BadZipFile) as err:
        cli.error(str(err))


if __name__ == "__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    main()
