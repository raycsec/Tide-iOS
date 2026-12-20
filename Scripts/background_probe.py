"""Verify one real background URLSession transfer on a booted iOS simulator."""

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
    result = subprocess.run(["xcrun", "simctl", *args], text=True, capture_output=True, timeout=12)
    if result.returncode:
        raise RuntimeError(f"simctl {args[0]} failed ({result.returncode})")
    return result.stdout.strip()


def run(device, bundle):
    nonce = str(uuid.uuid4()).upper()
    data = Path(simctl("get_app_container", device, bundle, "data"))
    if not data.is_absolute() or not (data / "Documents").is_dir():
        raise RuntimeError("Simulator data container unavailable")
    folder = data / "Documents" / ("Background-" + nonce)
    prefix = threading.Event()
    release = threading.Event()
    sent = threading.Event()
    counts = []
    errors = []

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
            if self.path != f"/{nonce}.jpg":
                self.send_error(404)
                return
            counts.append(1)
            if len(counts) != 1:
                errors.append("A second GET attempted to restart the transfer")
                self.send_error(410)
                return
            try:
                self.connection.settimeout(8)
                payload = (folder / "source.jpg").read_bytes()
                if not payload.startswith(b"\xff\xd8") or len(payload) < 8192:
                    raise ValueError("Invalid fixture")
                self.send_response(200)
                self.send_header("Content-Type", "image/jpeg")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(payload[:2048])
                self.wfile.flush()
                prefix.set()
                if not release.wait(timeout=30):
                    raise TimeoutError()
                if not (folder / "background").exists() or (folder / "foreground").exists():
                    errors.append("App was not in the background when the response resumed")
                    return
                self.wfile.write(payload[2048:])
                self.wfile.flush()
                sent.set()
            except (OSError, ValueError) as exc:
                errors.append("Loopback server failed: " + type(exc).__name__)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Response) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            simctl("launch", "--terminate-running-process", device, bundle, "-TideUITest",
                   "-BackgroundProbe", str(server.server_port), nonce)
            wait(lambda: prefix.is_set() and (folder / "started").exists(), 15, "the first 2 KiB")
            simctl("launch", device, "com.apple.mobilesafari")
            wait(lambda: (folder / "background").exists(), 8, "UIApplication background notification")
            print("Background probe: Safari active, 2 KiB sent, holding the remaining JPEG for 5 s", flush=True)
            time.sleep(5)
            release.set()
            wait(sent.is_set, 5, "completion of the loopback response")
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline and not (folder / "completed-in-background").exists():
                if (folder / "failed").exists() or errors:
                    break
                time.sleep(0.1)
            if (folder / "foreground").exists():
                raise RuntimeError("App returned to the foreground before the controlled activation")
            finished_in_background = (folder / "completed-in-background").exists()
            simctl("launch", device, bundle)
            wait(lambda: (folder / "foreground").exists() and (folder / "verified").exists(),
                 12, "foreground verification of the persisted row")
            payload = (folder / "source.jpg").read_bytes()
            if len(counts) != 1 or (folder / "verified").read_text() != hashlib.sha256(payload).hexdigest():
                raise RuntimeError("Request count or SHA-256 mismatch")
            print(f"PASS: background transport, one GET, {len(payload)} bytes, persisted JPEG and SHA-256 verified")
            if finished_in_background:
                print("PASS: transfer reached finished state while the app was in the background")
            else:
                print("DEFERRED: finished state confirmed after foreground activation only")
        finally:
            release.set()
            server.shutdown()
            thread.join(timeout=1)
            if folder.is_dir() and not folder.is_symlink():
                shutil.rmtree(folder)


if __name__ == "__main__":
    try:
        run(*sys.argv[1:])
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"FAIL: background transport: {exc}")
        sys.exit(1)
