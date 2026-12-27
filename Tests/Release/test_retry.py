"""Execute the real embedded workflow against an offline GitHub API substitute."""
import contextlib
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
from unittest.mock import patch

if len(sys.argv) > 2:
    raise SystemExit("Usage: python -B test_retry.py [Tide]")
WORKFLOW = (Path(sys.argv[1]) / ".github/workflows/retry-ios-runner.yml"
            if len(sys.argv) == 2 else Path(__file__).with_name("retry-ios-runner.yml"))
RAW = WORKFLOW.read_bytes()
print(f"Workflow {WORKFLOW.name} ({len(RAW)} bytes), sha256={hashlib.sha256(RAW).hexdigest()}")
YAML = RAW.decode("utf-8-sig").replace("\r\n", "\n")
SHELL = textwrap.dedent(YAML.split("        run: |\n", 1)[1])
assert SHELL.startswith("python3 - <<'PY'\n") and SHELL.rstrip().endswith("\nPY")
PROGRAM = compile(SHELL.split("\n", 1)[1].rsplit("\nPY", 1)[0], "retry-ios-runner.yml", "exec")
REPO = "sample/Tide-iOS"
HEAD = "a" * 40
ACQUISITION = "The job was not acquired by Runner of type hosted even after multiple attempts"
JOBS = "actions/runs/77/attempts/1/jobs?per_page=100"
ANNOTATIONS = "check-runs/99/annotations?per_page=100"
LATEST = "actions/workflows/ios.yml/runs?branch=main&event=push&per_page=1"
CURRENT = "actions/runs/77"
MAIN = "git/ref/heads/main"
POST = "actions/jobs/88/rerun"
RESULTS = []
FAILURES = []


class Fixture:
    def __init__(self):
        self.attempt = "1"
        self.original = dict(id=77, workflow_id=7, name="Tide iOS", head_sha=HEAD, run_attempt=1,
                             path=".github/workflows/ios.yml", event="push", head_branch="main",
                             status="completed", conclusion="failure", head_repository=dict(id=1, full_name=REPO))
        self.repo = dict(id=1, full_name=REPO, fork=False, default_branch="main")
        self.event = dict(action="completed", repository=self.repo, workflow_run=self.original)
        self.ios = dict(id=88, run_id=77, run_attempt=1, name="ios", head_sha=HEAD,
                        status="completed", conclusion="cancelled", steps=[], runner_id=0, runner_name="",
                        labels=["xcode-27"], check_run_url=f"https://api.github.com/repos/{REPO}/check-runs/99")
        self.ipad = dict(self.ios, id=89, name="ipad", steps=[dict(name="Tests")], conclusion="success")
        self.plan = dict(self.ipad, id=90, name="plan", labels=["ubuntu-24.04"])
        self.jobs = dict(total_count=3, jobs=[self.plan, self.ios, self.ipad])
        self.notes = [{"message": ACQUISITION}, {"message": "Internal server error."}]
        self.current = copy.deepcopy(self.original)
        self.latest = copy.deepcopy(self.original)
        self.main = dict(sha=HEAD)
        self.calls = []
        self.error = None

    def gh(self, argv, **args):
        assert argv[:3] == ["gh", "api", "--method"] and args["check"] and args["timeout"] <= 30
        assert argv[-1].startswith(f"repos/{REPO}/") and not args.get("shell")
        verb, path = argv[3], argv[-1].removeprefix(f"repos/{REPO}/")
        self.calls.append((verb, path))
        if path == self.error:
            raise subprocess.CalledProcessError(1, argv, stderr=b"secret response must not be printed")
        if self.error == "timeout" and path == POST:
            raise subprocess.TimeoutExpired(argv, timeout=25)
        if verb == "POST":
            assert path == POST
            self.current.update(status="queued", run_attempt=2)
            return subprocess.CompletedProcess(argv, 0, b"")
        assert verb == "GET"
        responses = {JOBS: self.jobs, ANNOTATIONS: self.notes, LATEST: {"workflow_runs": [self.latest]},
                     CURRENT: self.current, MAIN: {"object": self.main}}
        return subprocess.CompletedProcess(argv, 0, json.dumps(responses[path]).encode())

    def run(self, name, count=0, fail=False):
        self.calls.clear()
        output = io.StringIO()
        error = False
        with tempfile.TemporaryDirectory() as folder:
            event = Path(folder) / "event.json"
            event.write_text(json.dumps(self.event), encoding="utf-8")
            env = dict(GITHUB_REPOSITORY=REPO, GITHUB_REPOSITORY_ID="1", GITHUB_EVENT_PATH=str(event),
                       GITHUB_RUN_ATTEMPT=self.attempt)
            with patch.dict(os.environ, env, clear=True), patch("subprocess.run", self.gh), contextlib.redirect_stdout(output):
                try:
                    exec(PROGRAM, {})
                except SystemExit as exc:
                    error = exc.code != 0
                    if error:
                        assert "GitHub API" in str(exc) and "secret response" not in str(exc)
                except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
                    # A nonzero process exit must fail the entire job, with no additional requests.
                    assert "secret response" not in str(exc)
                    error = True
        actual = [request for request in self.calls if request[0] != "GET"]
        if actual != [("POST", POST)] * count:
            FAILURES.append((name, count, actual))
            return
        assert error == fail, (name, output.getvalue())
        if count:
            assert self.calls == [("GET", key) for key in (JOBS, ANNOTATIONS, CURRENT, LATEST, MAIN)] + actual
        RESULTS.append(name)


def check_structure():
    assert "uses:" not in YAML and "actions/checkout" not in YAML
    assert re.search(r"\npermissions:\n  actions: write\n  contents: read\n  checks: read\n\n", YAML)
    assert "branches: [main]" in YAML and 'workflows: ["Tide iOS"]' in YAML and "types: [completed]" in YAML
    assert "github.run_attempt == 1" in YAML and "github.event.workflow_run.run_attempt == 1" in YAML
    assert "cancel-in-progress: false" in YAML and "group: tide-ios-acquisition-" in YAML
    assert "$" + "{{" not in SHELL
    try:
        import yaml
    except ImportError:
        print("Optional PyYAML not installed; inspected workflow structure as text.")
    else:
        data = yaml.load(YAML, Loader=yaml.BaseLoader)
        assert data["on"] == {"workflow_run": {"branches": ["main"], "workflows": ["Tide iOS"], "types": ["completed"]}}
        assert data["permissions"] == {"actions": "write", "contents": "read", "checks": "read"}
        assert data["jobs"]["retry-ios"]["steps"][0]["run"].rstrip() == SHELL.rstrip()
        print("PASS: parsed listener YAML and exact permission set")
    if len(sys.argv) == 2:
        source = (Path(sys.argv[1]) / ".github/workflows/ios.yml").read_text(encoding="utf-8")
        assert re.search(r"^name: Tide iOS$", source, re.M)
        jobs = source.split("\njobs:\n", 1)[1]
        sections = re.split(r"^  ([A-Za-z0-9_-]+):", jobs, flags=re.M)
        assert len(sections) == 7 and set(sections[1::2]) == {"plan", "ios", "ipad"}
        for name, body in zip(sections[1::2], sections[2::2]):
            dependencies = re.findall(r"^    needs: *(.*)$", body, re.M)
            assert dependencies == ([] if name == "plan" else ["plan"])
        print("PASS: ios and ipad depend only on the shared plan, never on each other")


def main():
    if not __debug__:
        raise SystemExit("Run without -O")
    check_structure()
    state = Fixture()
    state.run("hosted acquisition failure with ipad already successful", 1)
    state.run("duplicate webhook after rerun request")
    state = Fixture()
    state.jobs = dict(total_count=2, jobs=[state.ios, state.ipad])
    state.run("compatible two-job workflow", 1)
    state = Fixture()
    state.jobs["jobs"].append(state.plan)
    state.jobs["total_count"] = 4
    state.run("duplicate plan")
    state = Fixture()
    state.ipad["conclusion"] = "skipped"
    state.run("packaging-only push", 1)
    state = Fixture()
    state.ipad["conclusion"] = "failure"
    state.ios.update(runner_name=None, runner_id=None, conclusion="timed_out")
    state.notes = [{"message": "The job timed out waiting for a GitHub-hosted runner."}]
    state.run("hosted timeout with failed ipad", 1)
    state = Fixture()
    state.ios["conclusion"] = "failure"
    state.notes = [{"message": "Failed to acquire a hosted runner."}]
    state.run("explicit acquisition failure", 1)
    for target, changes in {
        "repo": [dict(fork=True), dict(id=99), dict(full_name="other/Repo"), dict(default_branch="dev")],
        "event": [dict(action="requested")],
        "original": [dict(event="workflow_dispatch"), dict(event="pull_request"), dict(head_branch="feature"),
                     dict(head_repository=dict(id=2, full_name=REPO)), dict(head_repository=None),
                     dict(path=".github/workflows/other.yml"), dict(name="Other"), dict(run_attempt=2),
                     dict(conclusion="success"), dict(head_sha="invalid"), dict(id="77")],
        "ios": [dict(conclusion="success"), dict(status="queued"), dict(run_attempt=2), dict(run_id=78),
                dict(head_sha="b"*40), dict(steps=None), dict(steps=[dict(name="Build", conclusion="success"),
                dict(name="Simulator", conclusion="failure")]), dict(runner_id=15), dict(runner_name="mac"),
                dict(labels=["self-hosted"]), dict(check_run_url=None), dict(check_run_url="/check-runs/55?url=...")],
        "ipad": [dict(name="ios"), dict(name="new-job")],
        "plan": [dict(status="queued"), dict(conclusion="failure"), dict(conclusion="skipped"),
                 dict(head_sha="b"*40), dict(run_attempt=2), dict(run_id=78)],
        "jobs": [dict(total_count=4), dict(jobs=[], total_count=0)],
        "current": [dict(run_attempt=2), dict(status="in_progress"), dict(workflow_id=9), dict(conclusion="success")],
        "latest": [dict(id=80), dict(head_sha="b"*40), dict(run_attempt=2)],
        "main": [dict(sha="c"*40)],
    }.items():
        for change in changes:
            state = Fixture()
            getattr(state, target).update(change)
            state.run(f"{target} {change}")
    for message in ("", "Cancelled by a user.", "Internal server error", "Out of capacity", "Job timed out",
                    "Self-hosted runner did not start", "Failed to acquire a runner", "Build failed: " + ACQUISITION,
                    ACQUISITION + "\nCancelled by the user", ACQUISITION + "\nBilling issue",
                    ACQUISITION + "\nA higher priority request is waiting"):
        state = Fixture()
        state.notes = [{"message": message}]
        state.run(message)
    state = Fixture()
    state.attempt = "2"
    state.run("rerun of the retry listener")
    for error in (JOBS, ANNOTATIONS, CURRENT, LATEST, MAIN, POST, "timeout"):
        state = Fixture()
        state.error = error
        state.run("API error " + error, int(error in (POST, "timeout")), fail=True)
    if FAILURES:
        for name, count, actual in FAILURES:
            print(f"FAIL: {name}: expected {count} POSTs, got {actual}")
        raise SystemExit(f"FAIL: {len(RESULTS)}/{len(RESULTS) + len(FAILURES)} offline runs passed")
    print(f"PASS: {len(RESULTS)} offline runs, no network, only expected ios rerun POSTs")


if __name__ == "__main__":
    main()
