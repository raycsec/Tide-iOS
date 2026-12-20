"""Exercise warm and cold image transfers plus a dual-resource Live Photo."""

import hashlib
import http.server
import shutil
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path


def simctl(*args):
    result = subprocess.run(["xcrun", "simctl", *args], text=True, capture_output=True, timeout=30)
    if result.returncode:
        raise RuntimeError(f"simctl {args[0]} failed ({result.returncode})")
    return result.stdout.strip()


def run(device, bundle, *, live=False, cold=False):
    nonce = str(uuid.uuid4()).upper()
    data = Path(simctl("get_app_container", device, bundle, "data"))
    if not data.is_absolute() or not (data / "Documents").is_dir():
        raise RuntimeError("Simulator data container unavailable")
    folder = data / "Documents" / ("Background-" + nonce)
    routes = {f"/{nonce}.jpg": "source.jpg"}
    if live:
        routes[f"/{nonce}.mp4"] = "motion.mp4"
    prefix = {name: threading.Event() for name in routes.values()}
    release = threading.Event()
    sent = {name: threading.Event() for name in routes.values()}
    counts = dict.fromkeys(routes.values(), 0)
    lock = threading.Lock()
    errors = []

    def in_background():
        return (folder / "background").exists() and not (folder / "foreground").exists()

    def zero_confirmed():
        marker = folder / "background-at-zero"
        started = folder / "started"
        if not in_background() or not marker.is_file() or not started.is_file():
            return False
        transfer = started.read_text()
        return bool(transfer) and marker.read_text() == transfer

    def wait(predicate, seconds, description):
        deadline = time.monotonic() + seconds
        while True:
            if (folder / "failed").is_file():
                message = (folder / "failed").read_text()[:180].replace("\n", " ")
                raise RuntimeError(message)
            if errors:
                raise RuntimeError(errors[0])
            if predicate():
                return
            if time.monotonic() >= deadline:
                raise RuntimeError("Timed out waiting for " + description)
            time.sleep(0.1)

    class Response(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            name = routes.get(self.path)
            if name is None:
                self.send_error(404)
                return
            with lock:
                counts[name] += 1
                duplicate = counts[name] != 1
            if duplicate:
                errors.append(f"Unexpected repeat GET for {name}")
                self.send_error(410)
                return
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
                    if not release.wait(timeout=60):
                        raise TimeoutError()
                    if not zero_confirmed():
                        errors.append("Cold response released without a zero-progress background transition")
                        return
                self.send_response(200)
                self.send_header("Content-Type", "video/mp4" if movie else "image/jpeg")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                cut = 0
                if not cold:
                    cut = min(2048, len(payload) // 4)
                    self.wfile.write(payload[:cut])
                    self.wfile.flush()
                    prefix[name].set()
                    if not release.wait(timeout=60):
                        raise TimeoutError()
                # Let the still finish first to exercise the transfer's handoff
                # to a motion task that was already started in the foreground.
                if movie:
                    if not sent["source.jpg"].wait(timeout=2):
                        raise TimeoutError()
                    time.sleep(0.5)
                if not in_background():
                    errors.append("App was not in the background when the response resumed")
                    return
                self.wfile.write(payload[cut:])
                self.wfile.flush()
                sent[name].set()
            except (OSError, ValueError) as exc:
                errors.append(f"Loopback {name} failed: {type(exc).__name__}")

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Response) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            options = ["-LiveBackgroundProbe"] if live else ["-ColdBackgroundProbe"] if cold else []
            simctl("launch", "--terminate-running-process", device, bundle, "-TideUITest",
                   "-BackgroundProbe", str(server.server_port), nonce, *options)
            if cold:
                # Switch immediately after enqueue. The request itself may still
                # be waiting to connect, so never gate this launch on a GET.
                wait(lambda: (folder / "started").exists(), 30, "enqueue of the cold transfer")
            else:
                wait(lambda: all(event.is_set() for event in prefix.values()) and (folder / "started").exists(),
                     30, "foreground requests for " + ", ".join(prefix))
            if (folder / "background").exists():
                raise RuntimeError("The app left the foreground before all requests started")
            simctl("launch", device, "com.apple.mobilesafari")
            wait(lambda: (folder / "background").exists(), 16, "UIApplication background notification")
            if cold:
                wait(zero_confirmed, 2, "zero progress at the background transition")
                print("Cold start: Safari active, zero progress recorded, releasing headers and full JPEG", flush=True)
            else:
                print(f"Background probe: Safari active, holding {len(routes)} foreground GET(s) for 5 s", flush=True)
                time.sleep(5)
            release.set()
            wait(lambda: all(event.is_set() for event in sent.values()), 15 if cold else 5,
                 "completion of loopback responses")
            sent_time = time.monotonic()
            deadline = sent_time + 35
            while time.monotonic() < deadline and not (folder / "persisted-in-background").exists():
                if (folder / "failed").exists() or errors:
                    break
                time.sleep(0.1)
            if (folder / "foreground").exists():
                raise RuntimeError("App returned to the foreground before the controlled activation")
            finished_in_background = (folder / "completed-in-background").exists()
            print("Before activating Tide: {:.1f}s since final bytes, received callback={}, finished={}, persisted={}".format(
                time.monotonic()-sent_time, (folder / "received-in-background").exists(),
                finished_in_background, (folder / "persisted-in-background").exists()), flush=True)
            simctl("launch", device, bundle)
            wait(lambda: (folder / "foreground").exists() and (folder / "verified").exists(),
                 18, "foreground verification of the persisted row")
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
        finally:
            release.set()
            server.shutdown()
            thread.join(timeout=1)
            if folder.is_dir() and not folder.is_symlink():
                shutil.rmtree(folder)


if __name__ == "__main__":
    try:
        run(*sys.argv[1:])
        run(*sys.argv[1:], live=True)
        run(*sys.argv[1:], cold=True)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"FAIL: background transport: {exc}")
        sys.exit(1)
