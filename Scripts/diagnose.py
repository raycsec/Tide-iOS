"""Read one or more Tide ZIP/JSONL logs locally. Requires Python 3.9+."""
import argparse
from collections import Counter
from datetime import datetime, timedelta, timezone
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


def timestamp(value):
    result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if result.tzinfo is None:
        raise ValueError("missing time zone")
    return result.astimezone(timezone.utc)


def context(events, prefix):
    # Match the build and process which produced the report. The process
    # that imported it on a later launch may be entirely different.
    if len(prefix) < 8:
        raise ValueError("use at least eight characters of event_id")
    matches = [e for e in events if e["event_id"].upper().startswith(prefix.upper())]
    if len(matches) != 1:
        raise ValueError("unknown or ambiguous event_id")
    base = matches[0]
    info = base.get("fields", {})
    if info.get("producer") == "MetricKit":
        start = timestamp(info.get("report_start", info.get("report_end", base["at"])))
        end = timestamp(info.get("report_end", info.get("report_start", base["at"])))
        pid, build = info.get("process_id"), info.get("build")
    else:
        start = end = timestamp(base["at"])
        pid, build = base.get("pid"), base.get("build")
    start -= timedelta(seconds=60)
    end += timedelta(seconds=10)
    return [e for e in events if e is base or (
        start <= timestamp(e["at"]) <= end and
        (pid is None or str(e.get("pid")) == str(pid)) and
        (not build or str(e.get("build")) == str(build))
    )]


def selected(logs, args):
    unique = {}
    for path in logs:
        for e in read_log(path):
            unique.setdefault(e["event_id"], e)
    events = list(unique.values())
    if args.context:
        events = context(events, args.context)
    result = []
    for e in events:
        fields = e.get("fields", {})
        if args.batch and str(fields.get("batch_id", "")).upper() != args.batch.upper():
            continue
        if args.link_index is not None and str(fields.get("batch_index")) != str(args.link_index):
            continue
        if args.trace and e.get("trace") != args.trace:
            continue
        if args.task:
            target = args.task.upper()
            present = fields.get("transfer_id") if len(target) > 8 else e.get("task")
            if (present or "").upper() != target:
                continue
        if args.request and fields.get("request_id") != args.request:
            continue
        if args.generation and fields.get("generation_id") != args.generation:
            continue
        if args.problems and not e.get("problem"):
            continue
        result.append(e)
    return sorted(result, key=lambda e: e["at"])


def describe(event):
    meta = event.get("fields", {})
    parts = [event["at"], event["event"], "event_id=" + event["event_id"]]
    for name in ("trace", "task", "attempt", "code", "bytes", "elapsed_ms", "report"):
        if name in event:
            parts.append(f"{name}={event[name]}")
    keys = ("batch_id", "batch_index", "batch_total", "transfer_id", "request_id", "generation_id", "submission", "retry_source", "transaction", "transactions",
            "operation", "stage", "snapshot", "system_state", "system_received_bytes", "app_bytes",
            "system_expected_bytes", "system_error_code", "awaiting_file", "inventory_ms", "app_sample_age_ms",
            "progress_origin", "known", "missing", "handoffs", "fallback", "part", "method", "host", "route", "status", "final.host", "final.route",
            "landing", "server.error_code", "request_sent", "response_started", "protocol", "retry_gap_ms", "before_request_ms", "download_ms", "dns_ms", "connect_ms", "tls_ms",
            "range", "server.code", "server.message", "server.msg", "result", "previous_error", "failure",
            "error.domain", "error.code",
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
    for name in ("trace", "task", "request", "generation"):
        cli.add_argument("--" + name, help=f"only this {name} ID")
    cli.add_argument("--context", metavar="EVENT_ID", help="60 s before and 10 s after the original incident")
    cli.add_argument("--batch", metavar="BATCH_ID", help="only this link batch")
    cli.add_argument("--link-index", type=int, metavar="N", help="one-based row within --batch")
    cli.add_argument("--problems", action="store_true", help="only errors, retries and warnings")
    cli.add_argument("--json", action="store_true", help="preserve all technical fields as JSON Lines")
    args = cli.parse_args()
    if args.link_index is not None and (not args.batch or args.link_index < 1):
        cli.error("--link-index requires --batch and a positive row number")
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
