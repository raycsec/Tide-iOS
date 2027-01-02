#!/bin/bash
# Keep the driver's status; console tails alone lose primary Swift errors
# when Xcode emits successful jobs after a parallel frontend has failed.
set -u
if [[ $# -lt 4 ]]; then exit 64; fi
label=$1; raw=$2; report=$3; shift 3
"$@" > "$raw" 2>&1 || {
    rc=$?
    python3 - "$raw" "$report" "$label" "$rc" <<'PY'
from pathlib import Path
import re, sys
raw, report, label, code = sys.argv[1:]
lines = [f"{label}: failed (exit {code})."]
count = 0
# Do not publish environment dumps, user data, build command lines or
# absolute compiler invocation arguments. Only actual diagnostics.
match = re.compile(r"(?:(?P<file>(?:[^ :]+/)*[^ :]+\.(?:swift|m|mm|h|c|xcconfig)):(?P<line>\d+)(?::(?P<col>\d+))?:\s*)?(?P<severity>(?:fatal )?error|warning|note):\s*(?P<reason>.*)")
with open(raw, errors="replace") as f:
    for line in f:
        m = match.match(line.strip())
        if not m: continue
        if count < 100:
            name = m["file"]
            loc = f'{Path(name).name}:{m["line"]}:{m["col"] or "0"}: ' if name else ""
            lines.append(loc + m["severity"] + ": " + m["reason"][:800])
        count += 1
lines.append(f"Compiler diagnostics: {count} (up to 100 shown).")
Path(report).write_text("\n".join(lines) + "\n")
PY
    # The raw compiler streams originate from our public simulator-only
    # builds, no signing credentials, application data or device logs.
    gzip -c "$raw" > "${report%.txt}-compile.log.gz" || true
    [[ ! -f "$report" ]] || cat "$report" >&2
    exit "$rc"
}
