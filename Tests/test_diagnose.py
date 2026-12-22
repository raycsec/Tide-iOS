"""Offline regression tests for Scripts/diagnose.py. No real user reports."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

TOOL = Path(__file__).resolve().parents[1] / "Scripts" / "diagnose.py"


def event(index, time, pid=400, build="38", **fields):
    return {"at": "2026-06-01T" + time + ".000Z", "fields": fields,
            "event_id": f"A{index:07X}-1234-1234-1234-123456789ABC",
            "event": "request", "schema": 2, "pid": pid, "build": build, "problem": False}


class DiagnoseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.logs = []

    def package(self, rows):
        name = self.root / f"run{len(self.logs)}.zip"
        with zipfile.ZipFile(name, "w") as z:
            z.writestr("events.jsonl", "".join(json.dumps(r)+"\n" for r in rows))
        self.logs.append(name)

    def query(self, *args, ok=True):
        result = subprocess.run([sys.executable, "-B", str(TOOL), *self.logs, "--json", *args],
                                timeout=15, capture_output=True, encoding="utf-8")
        self.assertEqual(result.returncode, 0 if ok else 2, result.stderr)
        return [json.loads(s) for s in result.stdout.splitlines()]

    def test_short_and_extended_id(self):
        first = event(1, "11:00:01", transfer_id="ABCDEF0123456789")
        second = event(2, "11:00:02", transfer_id="ABCDEF0199999999")
        for row in (first, second):
            row["task"] = "ABCDEF01"
        self.package([first, second])
        self.assertEqual(self.query("--task", "abcdef01"), [first, second])
        self.assertEqual(self.query("--task", "abcdef0123456789"), [first])
        self.assertEqual(self.query("--task", "ABCDEF0199999999"), [second])

    def test_context_uses_the_affected_process(self):
        before = event(1, "15:01:00")
        after = event(2, "15:02:13")
        self.package([event(3, "15:00:59"), before, event(4, "15:02:01", pid=401),
                      event(5, "15:02:02", build="39"), after, event(6, "15:02:14")])
        crash = event(7, "22:15:00", pid=401, build="39")
        crash.update(event="crash", problem=True, fields={
            "producer": "MetricKit", "process_id": "400", "build": "38",
            "report_start": "2026-06-01T15:02:00.000Z", "report_end": "2026-06-01T15:02:03.000Z"})
        self.package([after, crash])
        self.assertEqual(self.query("--context", "a0000007"), [before, after, crash])
        self.assertEqual(self.query("--context", crash["event_id"][:18]), [before, after, crash])
        self.assertEqual(self.query("--context", crash["event_id"], "--problems"), [crash])
        self.assertEqual(self.query("--context", "A000", ok=False), [])
        self.assertEqual(self.query("--context", "B0000000", ok=False), [])

    def test_request_ids_and_parts_survive_merging(self):
        a = event(1, "15:00:00", generation_id="AAA", request_id="AAA-1", part="0")
        b = event(2, "15:00:01", generation_id="AAA", request_id="AAA-2", part="1")
        c = event(3, "15:00:02", generation_id="BBB", request_id="BBB-3")
        for e in (a, b, c):
            e.update(task="ABCD0001", trace="ABCD000123456789")
        self.package([b, c])
        self.package([a, b])
        self.assertEqual(self.query("--generation", "AAA"), [a, b])
        self.assertEqual(self.query("--task", a["task"]), [a, b, c])
        self.assertEqual(self.query("--trace", a["trace"], "--request", "AAA-2"), [b])

    def test_batch_row_across_packages(self):
        start = event(1, "12:00:00", batch_id="AB01", operation="batch.start")
        initial = event(2, "12:00:01", batch_id="AB01", batch_index="2", batch_total="12")
        retry = event(3, "12:00:02", batch_id="AB01", batch_index="2", request_id="R-2")
        initial["problem"] = True
        other = event(4, "12:00:03", batch_id="CD01", batch_index="2")
        last = event(5, "12:00:04", batch_id="AB01", batch_index="12")
        self.package([start, initial, other])
        self.package([retry, initial, last])
        self.assertEqual(self.query("--batch", "ab01"), [start, initial, retry, last])
        self.assertEqual(self.query("--batch", "AB01", "--link-index", "2"), [initial, retry])
        self.assertEqual(self.query("--batch", "AB01", "--link-index", "2", "--problems"), [initial])
        self.assertEqual(self.query("--batch", "AB01", "--link-index", "0", ok=False), [])
        self.assertEqual(self.query("--link-index", "2", ok=False), [])

    def test_rejects_unsupported_input(self):
        self.package([{"schema": 1}])
        self.assertEqual(self.query(ok=False), [])


if __name__ == "__main__":
    unittest.main()
