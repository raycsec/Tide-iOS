"""Three independent loopback servers, one long-lived simulator app process."""

import concurrent.futures
import hashlib
import http.server
import json
import re
import shutil
import socket
import select
import socketserver
import zipfile
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path


def simctl(*args):
    # CoreSimulator may take tens of seconds to attach to a running app on
    # a busy host. This deadline only covers the host-side simctl operation.
    # The GET, completion, and cold-start deadlines are measured separately.
    deadline = 85 if args[0] in ("launch", "io") else 30
    result = subprocess.run(["xcrun", "simctl", *args], text=True, capture_output=True, timeout=deadline)
    if result.returncode:
        raise RuntimeError(f"simctl {args[0]} failed ({result.returncode})")
    return result.stdout.strip()


def report_process_exit(device, since):
    # CI-only. Print stable categories and in-app symbols if the simulator
    # has replaced Tide, never the report contents, paths or command line.
    reports = Path.home() / "Library" / "Logs" / "DiagnosticReports"
    simulator = Path.home() / "Library" / "Developer" / "CoreSimulator" / "Devices" / device
    found = False
    for directory in (reports, simulator / "data" / "Library" / "Logs" / "CrashReporter"):
        for file in directory.glob("Tide-*.ips"):
            try:
                if file.stat().st_mtime < since or file.stat().st_size > 6_000_000:
                    continue
                payload = json.loads(file.read_text().split("\n", 1)[1])
                if payload.get("procName") != "Tide":
                    continue
                reason = payload.get("termination") or {}
                exception = payload.get("exception") or {}
                labels = [str(exception.get("type")), str(reason.get("namespace")), str(reason.get("code"))]
                print("Simulator process exit:", *(re.sub(r"[^a-zA-Z0-9_]", "", label)[:50] for label in labels), flush=True)
                images = payload.get("usedImages", [])
                for thread in payload.get("threads", []):
                    if not thread.get("triggered", False):
                        continue
                    for item in thread.get("frames", [])[:24]:
                        idx = item.get("imageIndex", -1)
                        if 0 <= idx < len(images) and images[idx].get("name") == "Tide":
                            symbol = re.sub(r"[^a-zA-Z0-9_. ]", "", item.get("symbol") or "")
                            print("Tide frame:", symbol[:100], flush=True)
                found = True
            except (ValueError, IndexError, KeyError, OSError, TypeError, AttributeError):
                continue
    if not found:
        print("No matching simulator exit report at this point", flush=True)


class LoopbackHTTPServer(http.server.ThreadingHTTPServer):
    """Serve numeric simulator fixtures without blocking on reverse DNS."""

    def __init__(self, handler):
        super().__init__(("127.0.0.1", 0), handler)

    def server_bind(self):
        # HTTPServer normally resolves getfqdn() after binding. A resolver
        # timeout there can consume much of the app's next-command window.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class Series:
    def __init__(self, device, bundle):
        self.device, self.bundle = device, bundle
        data = Path(simctl("get_app_container", device, bundle, "data"))
        if not data.is_absolute() or not (data / "Documents").is_dir():
            raise RuntimeError("Simulator data container unavailable")
        self.data = data
        self.token = str(uuid.uuid4()).upper()
        self.root = data / "Documents" / ("BackgroundSeries-" + self.token)
        self.root.mkdir(mode=0o700)
        self.pid = None
        self.ready = True

    def start(self, case, port, nonce):
        if not self.ready:
            raise RuntimeError("Previous round did not finish cleanup")
        self.ready = False
        if case == "cold":
            simctl("launch", "--terminate-running-process", self.device, self.bundle, "-TideUITest",
                   "-BackgroundProbe", str(port), nonce, self.token)
        else:
            # Publish the entire command atomically. No URL, path or mode
            # originates in the file; Swift fixes the order and host itself.
            tmp = self.root / (case + ".tmp")
            tmp.write_text(f"{port} {nonce}", encoding="ascii")
            tmp.replace(self.root / (case + ".request"))

    def verify_process(self, folder):
        accepted = (folder / "accepted").read_text()
        cleaned = (folder / "cleaned").read_text()
        if not accepted.isdecimal() or accepted != cleaned:
            raise RuntimeError("Invalid simulator round acknowledgement")
        if self.pid is not None and self.pid != accepted:
            raise RuntimeError("The simulator app restarted during the series")
        self.pid = accepted
        self.ready = True


def observe_replacement(series, folder, case):
    """Record recovery evidence after a PID change. Never convert it into a pass."""
    task = str(uuid.UUID((folder / "started").read_text().strip())).upper()
    nonce = str(uuid.UUID(folder.name)).upper()
    # These are simulator-generated resources. Never print task titles,
    # response messages, user paths or any URL.
    locations = [series.data / "Library" / "Application Support" / "Transfers" / task]
    if not locations[0].is_dir():
        try:
            base = Path(simctl("get_app_container", series.device, series.bundle, "group.app.raysec.tide"))
            if base.is_absolute():
                locations.append(base / "Transfers" / task)
        except (OSError, RuntimeError, subprocess.TimeoutExpired):
            pass
    last = None
    deadline = time.monotonic() + 18
    while time.monotonic() < deadline:
        for directory in locations:
            state = directory / "task.json"
            if not state.is_file() or state.is_symlink() or state.stat().st_size > 512_000:
                continue
            obj = json.loads(state.read_bytes())
            if obj.get("id") != task or not re.fullmatch("http://127[.]0[.]0[.]1:[0-9]+/" + nonce + "[.]jpg",
                                                        str(obj.get("source", ""))):
                continue
            phases = {"等待": "waiting", "下载中": "running", "已暂停": "paused", "处理中": "processing",
                      "已完成": "finished", "失败": "failed", "已取消": "cancelled"}
            phase = phases.get(obj.get("phase"), "unknown")
            sample = {"phase": phase, "case": case}
            for key in ("attempt", "handoffs", "receivedBytes", "responseIssueCode"):
                if type(obj.get(key)) is int:
                    sample[key] = obj[key]
            for src, dst in (("source.jpg", "image.jpg"), ("motion.mp4", "motion.mp4")):
                if not (folder / src).exists():
                    continue
                file = directory / dst
                sample[dst] = (file.is_file() and not file.is_symlink()
                               and file.stat().st_size == (folder / src).stat().st_size
                               and hashlib.sha256(file.read_bytes()).digest() ==
                               hashlib.sha256((folder / src).read_bytes()).digest())
            if sample != last:
                print("Replacement process recovery:", json.dumps(sample, sort_keys=True), flush=True)
                last = sample
            if phase in ("finished", "failed", "cancelled", "paused"):
                return
        time.sleep(0.25)
    if last is None:
        print("Replacement process: no matching fixture state found", flush=True)


def run(series, case):
    device, bundle = series.device, series.bundle
    cold, live = case == "cold", case == "live"
    nonce = str(uuid.uuid4()).upper()
    folder = series.root / nonce
    routes = {f"/{nonce}.jpg": "source.jpg"}
    if live:
        routes[f"/{nonce}.mp4"] = "motion.mp4"
    prefix = {name: threading.Event() for name in routes.values()}
    release = threading.Event()
    sent = {name: threading.Event() for name in routes.values()}
    counts = dict.fromkeys(routes.values(), 0)
    lock = threading.Lock()
    errors = []
    diagnostic_only = threading.Event()
    stamps = {}
    launched_at = time.time()
    origin = time.monotonic()

    def stamp(stage):
        with lock:
            stamps.setdefault(stage, time.monotonic() - origin)

    def diagnostics(stage):
        with lock:
            timing = " ".join(f"{key}={value:.2f}s" for key, value in stamps.items())
            requests = dict(counts)
        callbacks = [name for name in ("received", "processing", "completed", "persisted")
                     if (folder / (name + "-in-background")).exists()]
        print(f"Probe {case} ({stage}) GETs={requests}, callbacks={callbacks}, {timing}", flush=True)
        marker = folder / "accepted"
        if marker.is_file():
            pid = marker.read_text().strip()
            if re.fullmatch("[1-9][0-9]{0,7}", pid):
                try:
                    status = subprocess.run(["ps", "-p", pid, "-o", "state=,rss=,pcpu="],
                                            text=True, capture_output=True, timeout=2)
                    print("  process state / RSS KiB / CPU %:", status.stdout.strip()[:80] or "gone", flush=True)
                except (OSError, subprocess.TimeoutExpired):
                    print("  no process sample", flush=True)
        markers = [name for name in ("browser-opened", "browser-failed", "foreground", "active-again", "checking-pair", "verified", "cleaned")
                   if (folder / name).is_file()]
        status = folder / "last-state"
        print("  lifecycle:", markers, "last state:", status.read_text()[:64] if status.is_file() else "pending", flush=True)
        for name in ("start", "bg2", "bg10", "bg25", "bg50", "return"):
            sample = folder / ("inventory-" + name)
            if sample.is_file():
                print(f"  {name}: {sample.read_text()[:480]}", flush=True)

    def cold_timeout():
        # An activation can wake a delayed task. Collect that evidence, but
        # never serve the JPEG or accept a foreground recovery as a pass.
        diagnostic_only.set()
        diagnostics("60s cold deadline")
        had_get = counts["source.jpg"] > 0
        stamp("diagnostic-launch")
        simctl("launch", device, bundle)
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            if (folder / "foreground").exists() and counts["source.jpg"] and (folder / "inventory-return").is_file():
                break
            time.sleep(0.1)
        diagnostics("foreground diagnosis only")
        if had_get:
            reason = "GET arrived but its response did not finish within 60s"
        elif counts["source.jpg"]:
            reason = "first GET only observed after the diagnostic launch"
        else:
            reason = "no matching GET even after the diagnostic launch"
        raise RuntimeError("cold timeout: " + reason)

    def in_background():
        return (folder / "background").exists() and not (folder / "foreground").exists()

    def zero_confirmed():
        marker = folder / "background-at-zero"
        started = folder / "started"
        if not in_background() or not marker.is_file() or not started.is_file():
            return False
        transfer = started.read_text()
        return bool(transfer) and marker.read_text() == transfer

    def wait(predicate, seconds, description, *, until=None):
        deadline = time.monotonic() + seconds
        while True:
            for marker in (series.root / "failed", folder / "failed"):
                if marker.is_file():
                    raise RuntimeError(marker.read_text()[:180].replace("\n", " "))
            if errors:
                raise RuntimeError(errors[0])
            if until is not None:
                until()
            if predicate():
                return
            if time.monotonic() >= deadline:
                raise RuntimeError("Timed out waiting for " + description)
            time.sleep(0.1)

    def preparing():
        for marker in ("accepted", "enqueued", "started"):
            if marker not in stamps and (folder / marker).is_file():
                stamp(marker)
        elapsed = time.monotonic() - origin - stamps["command"]
        for threshold in (15, 60):
            label = f"warmup{threshold}"
            if elapsed >= threshold and label not in stamps:
                stamp(label)
                diagnostics(f"{threshold}s waiting for foreground enqueue or GET")

    submissions = {}
    first_peers = {}
    class Response(http.server.BaseHTTPRequestHandler):
        # Match persistent HTTP responses used by media servers, so that
        # URLSession can consume the entire body before the socket closes.
        protocol_version = "HTTP/1.1"

        def setup(self):
            super().setup()
            self.connection.settimeout(10)

        def log_message(self, *_):
            pass

        def do_GET(self):
            if cold and self.path == f"/{nonce}.jpg.foreground":
                stamp("browser-page")
                body = b"<!doctype html><title>Background probe</title>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            name = routes.get(self.path)
            if name is None:
                self.send_error(404)
                return
            marker = self.headers.get("X-Tide-Probe-ID")
            with lock:
                counts[name] += 1
                duplicate = counts[name] != 1
                first_marker = submissions.setdefault(name, marker)
                first_peer = first_peers.setdefault(name, self.connection)
            stamp(name + "-GET")
            if diagnostic_only.is_set():
                self.send_error(503)
                return
            if duplicate:
                stamp(name + "-duplicate-GET")
                origin_label = ("unmarked request" if not marker or not first_marker
                                else "same submission" if marker == first_marker else "different submission")
                try:
                    readable, _, _ = select.select([first_peer], [], [], 0)
                    peer = "closed" if readable and not first_peer.recv(1, socket.MSG_PEEK) else "no EOF observed"
                except (OSError, ValueError):
                    peer = "unavailable"
                print(f"Duplicate GET for {name} ({origin_label}), initial peer: {peer}", flush=True)
                if origin_label != "same submission" or counts[name] > 2:
                    errors.append(f"Unexpected repeat GET for {name} ({origin_label})")
                    self.send_error(409)
                    return
                # Let a replay of the *same* system task finish, so the archive
                # records the resulting transactions instead of a fabricated
                # missing file error. The final one-GET assertion still applies.
                stamp(name + "-replay")
            try:
                self.connection.settimeout(8)
                payload = (folder / name).read_bytes()
                movie = name == "motion.mp4"
                valid = payload[4:8] == b"ftyp" if movie else payload.startswith(b"\xff\xd8")
                if not valid or len(payload) < (512 if live else 8192):
                    raise ValueError(f"Invalid {name} fixture")
                if cold:
                    # Leave even the HTTP headers unsent until the app reports
                    # that the exact row was at zero when Safari took over.
                    if not release.wait(timeout=120):
                        raise TimeoutError()
                    if diagnostic_only.is_set() or not zero_confirmed():
                        errors.append("Cold response released without a zero-progress background transition")
                        return
                self.send_response(200)
                self.send_header("Content-Type", "video/mp4" if movie else "image/jpeg")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                stamp(name + "-headers")
                cut = 0
                if not cold:
                    cut = min(2048, len(payload) // 4)
                    self.wfile.write(payload[:cut])
                    self.wfile.flush()
                    prefix[name].set()
                    if not release.wait(timeout=120):
                        raise TimeoutError()
                # Let the still finish first to exercise the transfer's handoff
                # to a motion task that was already started in the foreground.
                if movie:
                    if not sent["source.jpg"].wait(timeout=2):
                        raise TimeoutError()
                    time.sleep(0.5)
                if diagnostic_only.is_set() or not in_background():
                    errors.append("App was not in the background when the response resumed")
                    return
                self.wfile.write(payload[cut:])
                self.wfile.flush()
                stamp(name + "-sent")
                sent[name].set()
            except (BrokenPipeError, ConnectionResetError) as exc:
                if not cold or duplicate:
                    errors.append(f"Loopback {name} failed: {type(exc).__name__}")
                else:
                    # Preserve the task for the full observation period. A
                    # disconnected socket is not a confirmed app cancellation.
                    stamp(name + "-disconnected")
                    print("Cold response lost connection before confirmation:",type(exc).__name__,flush=True)
            except (OSError, ValueError) as exc:
                errors.append(f"Loopback {name} failed: {type(exc).__name__}")

    with LoopbackHTTPServer(Response) as server:
        stamp("bound")
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        switch = concurrent.futures.ThreadPoolExecutor(max_workers=1)
        safari = None
        try:
            stamp("launch" if cold else "command")
            series.start(case, server.server_port, nonce)
            if cold:
                # Switch immediately after enqueue. The request itself may still
                # be waiting to connect, so never gate this launch on a GET.
                wait(lambda: (folder / "started").exists(), 60, "enqueue of the cold transfer")
                stamp("started")
            else:
                # Match TransferRecovery.requestTimeout for the warm GETs only.
                # No response may finish before Safari opens. Cold-start and
                # background-response deadlines are independent of this setup.
                wait(lambda: all(event.is_set() for event in prefix.values()) and (folder / "started").exists(),
                     120, "foreground requests for " + ", ".join(prefix), until=preparing)
            if not cold and (folder / "background").exists():
                raise RuntimeError("The app left the foreground before all requests started")
            stamp("ready")
            # simctl may return well after didEnterBackground. Gate the
            # server on the app's lifecycle event, not the host tool's exit.
            def open_browser():
                if cold:
                    # The app requests Safari immediately after persisting
                    # the start marker. No response leaves the server until
                    # the same task is observed in the background at zero.
                    until = time.monotonic() + 5
                    while time.monotonic() < until:
                        if (folder / "background").exists():
                            return
                        if (folder / "browser-failed").exists():
                            break
                        time.sleep(0.05)
                    stamp("browser-fallback")
                return simctl("launch", device, "com.apple.mobilesafari")

            safari = switch.submit(open_browser)

            def transitioned():
                if safari.done():
                    safari.result()
                return (folder / "background").exists()

            wait(transitioned, 85, "UIApplication background notification")
            stamp("Safari")
            if cold:
                wait(zero_confirmed, 2, "zero progress at the background transition")
                stamp("zero-confirmed")
                # The server verifies the same marker again immediately
                # before sending any headers, even when the GET arrives late.
                print("Cold start: Safari active, zero progress recorded, releasing headers and full JPEG", flush=True)
            else:
                print(f"Background probe: Safari active, holding {len(routes)} foreground GET(s) for 5 s", flush=True)
                time.sleep(5)
            released = time.monotonic()
            stamp("release")
            release.set()
            reported = False

            def check_stage():
                nonlocal reported
                elapsed = time.monotonic() - released
                if not reported and elapsed >= 15:
                    reported = True
                    diagnostics("15s since release")
                if cold and elapsed >= 60:
                    with lock:
                        final = stamps.get("source.jpg-sent")
                    if final is None or final - (released - origin) > 60:
                        cold_timeout()

            wait(lambda: all(event.is_set() for event in sent.values()), 60 if cold else 5,
                 "completion of loopback responses", until=check_stage)
            sent_time = time.monotonic()
            # Capture the 50 s in-app inventory for delayed delegate delivery.
            # Activation never counts as a successful background persistence.
            deadline = min(sent_time + 55, released + 60) if cold else sent_time + 55
            while time.monotonic() < deadline and not (folder / "persisted-in-background").exists():
                if (folder / "failed").exists() or errors:
                    break
                if time.monotonic() - sent_time >= 35 and "late-delivery" not in stamps:
                    stamp("late-delivery")
                    diagnostics("35s since final bytes")
                check_stage()
                time.sleep(0.1)
            if (folder / "foreground").exists():
                raise RuntimeError("App returned to the foreground before the controlled activation")
            finished_in_background = (folder / "completed-in-background").exists()
            print("Before activating Tide: {:.1f}s since final bytes, received callback={}, finished={}, persisted={}".format(
                time.monotonic()-sent_time, (folder / "received-in-background").exists(),
                finished_in_background, (folder / "persisted-in-background").exists()), flush=True)
            diagnostics("before foreground")
            before = folder / "persisted-in-background"
            if before.is_file():
                expected = [hashlib.sha256((folder / name).read_bytes()).hexdigest() for name in routes.values()]
                if before.read_text().splitlines() != expected:
                    raise RuntimeError("Background source verification mismatch before activation")
                label = "paired Live Photo with timed metadata" if live else "JPEG"
                print(f"Verified before foreground: {case}, {label}, {len(expected)} source hash(es)", flush=True)
            safari.result()
            stamp("return")
            launch_output = simctl("launch", device, bundle)
            print(f"Simulator reactivation command: {time.monotonic() - origin - stamps['return']:.1f}s", flush=True)
            returned_pid = launch_output.rpartition(":")[2].strip()
            if returned_pid.isdecimal() and returned_pid != (folder / "accepted").read_text().strip():
                try:
                    observe_replacement(series, folder, case)
                except (ValueError, OSError, TypeError) as exc:
                    print("Cannot sample replacement:", type(exc).__name__, flush=True)
                raise RuntimeError("The simulator replaced the original Tide process on return")
            stamp("activation-command-complete")
            wait(lambda: (folder / "foreground").exists() and (folder / "verified").exists()
                 and (folder / "cleaned").exists(), 30, "foreground verification and cleanup")
            series.verify_process(folder)
            stamp("verified")
            print(f"Validated and cleaned {case} after reactivation in "
                  f"{stamps['verified']-stamps['activation-command-complete']:.1f}s", flush=True)
            payloads = [(folder / name).read_bytes() for name in routes.values()]
            hashes = [hashlib.sha256(payload).hexdigest() for payload in payloads]
            if any(n != 1 for n in counts.values()) or (folder / "verified").read_text().splitlines() != hashes:
                raise RuntimeError("Request count or SHA-256 mismatch")
            if live:
                print("PASS: background Live Photo transport, two foreground GETs, both SHA-256 digests and paired JPEG/MOV verified")
            elif cold:
                print(f"PASS: background cold start, one GET, all {len(payloads[0])} bytes released after leaving at 0%, persisted JPEG and SHA-256 verified")
            else:
                print(f"PASS: background transport, one GET, {len(payloads[0])} bytes, persisted JPEG and SHA-256 verified")
            if finished_in_background:
                subject = "Live Photo assembly" if live else "cold transfer" if cold else "transfer"
                print(f"PASS: {subject} reached finished state while the app was in the background")
            else:
                subject = "Live Photo assembly" if live else "cold transfer" if cold else "finished state"
                print(f"DEFERRED: {subject} confirmed after foreground activation only")
        except (OSError, RuntimeError, subprocess.TimeoutExpired):
            diagnostics("failure")
            report_process_exit(device, launched_at)
            diagnostic_only.set()
            if folder.is_dir() and not (folder / "cleaned").exists():
                (folder / "abort").touch()
            if safari is not None:
                concurrent.futures.wait([safari], timeout=86)
            if in_background() or safari is not None:
                simctl("launch", device, bundle)
            if folder.is_dir():
                deadline = time.monotonic() + 12
                while not (folder / "cleaned").exists() and time.monotonic() < deadline:
                    time.sleep(0.1)
                if (folder / "cleaned").exists():
                    series.verify_process(folder)
            raise
        finally:
            release.set()
            switch.shutdown(wait=True)
            server.shutdown()
            thread.join(timeout=1)
            sample = series.root / "BackgroundSample.zip"
            if sample.is_file():
                with zipfile.ZipFile(sample) as archive:
                    if set(archive.namelist()) != {"Background.txt", "events.jsonl"} or archive.testzip() is not None:
                        raise RuntimeError("Invalid background event archive")
                    data = archive.read("events.jsonl")
                    if b"://" in data or nonce.encode() in data or series.token.encode() in data:
                        raise RuntimeError("Unredacted URL in simulator diagnostic archive")
                    rows = [json.loads(line) for line in data.splitlines()]
                    if rows:
                        shutil.copyfile(sample, "out/BackgroundSample.zip")
                        print(f"Captured {len(rows)} background events for {len(set(e['trace'] for e in rows))} transfers", flush=True)
            if series.ready and folder.is_dir() and not folder.is_symlink():
                shutil.rmtree(folder)


def run_series(device, bundle):
    series = Series(device, bundle)
    failed = False
    try:
        # Boot Safari separately. The cold case still launches a new Tide
        # process and must leave with no headers or media bytes delivered.
        simctl("launch", device, "com.apple.mobilesafari")
        for name in ("cold", "still", "live"):
            try:
                run(series, name)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
                print(f"FAIL: background transport ({name}): {exc}", flush=True)
                failed = True
                if not series.ready or (series.root / "failed").is_file():
                    break
        if not failed:
            print("PASS: one app process verified all three background rounds", flush=True)
        return 1 if failed else 0
    finally:
        if series.root.is_dir() and not series.root.is_symlink():
            shutil.rmtree(series.root)


if __name__ == "__main__":
    try:
        sys.exit(run_series(*sys.argv[1:]))
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"FAIL: background series: {exc}", flush=True)
        sys.exit(1)
