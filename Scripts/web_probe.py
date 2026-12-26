"""Test the real simulator pipeline using local generated media and disposable test keys."""
import collections
import json
import zipfile
import http.server
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

from background_probe import LoopbackHTTPServer, simctl

DOM = """<!doctype html><html><head><meta name="viewport" content="width=device-width">
<title>Gallery</title><link rel="stylesheet" href="page.css"></head>
<body style="min-height:2600px">
<img src="first.png"><a href="full.jpg"><img src="small.png"></a>
<img src="dead.png"><button data-mfp-src="card.html"></button>
<a href="related.html"><img src="first.png">More</a>
<a href="day.mp4">Day</a><a href="night.mp4">Night</a>
<a href="master.m3u8">First</a><a href="vod.mpd">Second</a>
<a href="protected.m3u8">Not available</a>
<div id="component"></div><script>
function paint(node, name) {
 const img=document.createElement("img"); img.src=[name,"png"].join("."); node.appendChild(img);
}
paint(document.getElementById("component").attachShadow({mode:"open"}), "shadow");
addEventListener("scroll",()=>paint(document.body,"scroll"),{once:true});
</script></body></html>"""
MASTER = """#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=220000,RESOLUTION=640x360,FRAME-RATE=25
lo.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720,FRAME-RATE=50
hi.m3u8
"""
VOD = """#EXTM3U
#EXT-X-TARGETDURATION:3
#EXT-X-MEDIA-SEQUENCE:257
#EXT-X-KEY:METHOD=AES-128,URI="first.key"
#EXTINF:1,
first.bin
#EXT-X-KEY:METHOD=AES-128,URI="second.key",IV=0xabcd
#EXTINF:1,
second.bin
#EXT-X-ENDLIST
"""


def test(device, bundle):
    token = str(uuid.uuid4()).upper()
    docs = Path(simctl("get_app_container", device, bundle, "data")) / "Documents"
    if not docs.is_dir() or not docs.is_absolute():
        raise RuntimeError("No simulator data container")
    root = docs / ("WebTest-" + token)
    root.mkdir(mode=0o700)
    keys = [os.urandom(16), os.urandom(16)]
    counts = collections.Counter()
    lock = threading.Lock()
    reconnect_ids = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_HEAD(self):
            self.respond(True)

        def do_GET(self):
            self.respond(False)

        def respond(self, head):
            if not self.path.startswith("/" + token + "/"):
                self.send_error(404)
                return
            name = self.path.split("/")[-1].split("?")[0]
            with lock:
                if not head:
                    counts[name] += 1
                occurrence = counts[name]
                if not head and name == "reconnect.jpg":
                    reconnect_ids.append(self.headers.get("X-Tide-Probe-ID", ""))
            if not head and name == "reconnect.jpg" and occurrence == 1:
                # No response, including headers. An idempotent GET may be
                # reissued by URLSession, or the application may need to retry.
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
                self.connection.close()
                return
            movie = (root / "sample.mp4").read_bytes()
            mid = len(movie) // 2
            mpd = f"""<MPD type="static"><Period><AdaptationSet mimeType="video/mp4">
                <Representation id="test" width="640" height="480" bandwidth="650000">
                <SegmentList><Initialization sourceURL="source" range="0-{mid-1}"/>
                <SegmentURL media="source" mediaRange="{mid}-{len(movie)-1}"/></SegmentList>
                </Representation></AdaptationSet></Period></MPD>"""
            fixtures = {
                "index.html": ("text/html", DOM),
                "card.html": ("text/html", '<img src="extra.png">'),
                "related.html": ("text/html", '<img src="related.png">'),
                "page.css": ("text/css", "body{background-image:url(wall.png)}"),
                "master.m3u8": ("application/vnd.apple.mpegurl", MASTER),
                "hi.m3u8": ("application/vnd.apple.mpegurl", VOD),
                "lo.m3u8": ("application/vnd.apple.mpegurl", VOD),
                "protected.m3u8": ("application/vnd.apple.mpegurl", '#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://fixture"\n#EXTINF:2,\nblocked.ts\n#EXT-X-ENDLIST\n'),
                "vod.mpd": ("application/dash+xml", mpd),
            }
            headers, status = {}, 200
            if name == "diagnostic.html":
                if occurrence == 1:
                    mime, status = "application/json", 403
                    data = json.dumps({"code": 10008, "message": "permission denied token=DO-NOT-EXPORT-MESSAGE",
                                       "account": "DO-NOT-EXPORT-ACCOUNT", "url": "DO-NOT-EXPORT-BODY"}).encode()
                    headers["Set-Cookie"] = "session=DO-NOT-EXPORT-COOKIE"
                    headers["X-Request-ID"] = "10F4A9120000ABCD"
                else:
                    mime, data = "text/html", b'<html><title>DO-NOT-EXPORT-TITLE</title><img src="first.png"></html>'
            elif name in fixtures:
                mime, text = fixtures[name]
                data = text.encode()
            elif name == "oversized-error.png":
                # Bounded fixture, slightly over the erroneous-response ceiling.
                mime, data = "text/html", b"e" * (1_048_576 + 8_192)
            elif name == "dead.png":
                self.send_error(404)
                return
            elif name == "reconnect.jpg":
                mime, data = "image/jpeg", (root / "image.png").read_bytes()
            elif name.endswith((".png", ".jpg")):
                mime, data = "image/png", (root / "image.png").read_bytes()
            elif name.endswith(".mp4"):
                mime, data = "video/mp4", movie
            elif name == "source":
                mime = "video/mp4"
                ranges = {f"bytes=0-{mid-1}": (0, mid), f"bytes={mid}-{len(movie)-1}": (mid, len(movie))}
                interval = ranges.get(self.headers.get("Range"))
                if not interval:
                    self.send_error(416)
                    return
                left, right = interval
                data, status = movie[left:right], 206
                headers["Content-Range"] = f"bytes {left}-{right-1}/{len(movie)}"
            elif name in ("first.key", "second.key"):
                mime, data = "application/octet-stream", keys[int(name == "second.key")]
            elif name in ("first.bin", "second.bin"):
                if name == "second.bin" and occurrence == 1:
                    self.send_error(503)
                    return
                index = int(name == "second.bin")
                payload = movie[mid:] if index else movie[:mid]
                vector = (0xabcd if index else 257).to_bytes(16, "big")
                data = subprocess.run(["openssl", "enc", "-aes-128-cbc", "-K", keys[index].hex(),
                                       "-iv", vector.hex()], input=payload, capture_output=True).stdout
                mime = "application/octet-stream"
            else:
                self.send_error(404)
                return
            self.send_response(status)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            for key, value in headers.items():
                self.send_header(key, value)
            self.end_headers()
            if not head:
                try:
                    self.wfile.write(data)
                except (BrokenPipeError, ConnectionResetError):
                    if name != "oversized-error.png":
                        raise

    try:
        with LoopbackHTTPServer(Handler) as server:
            print("Starting local web and stream fixture", flush=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                simctl("launch", "--terminate-running-process", device, bundle, "-TideUITest",
                       "-WebTransferProbe", str(server.server_port), token, "-AppleLanguages", "(zh-Hans)")
                report = root / "report"
                end = time.monotonic() + 275
                text = ""
                while time.monotonic() < end:
                    if report.is_file():
                        text = report.read_text(encoding="utf8")
                        if "FAIL:" in text or "PASS: web transfer suite complete" in text:
                            break
                    time.sleep(0.3)
                print(text, flush=True)
                if "PASS: web transfer suite complete" not in text:
                    raise RuntimeError("Web fixture failed or timed out")
                if "PASS: bounded 12-item gallery" not in text or counts["queued-11.png"] != 0:
                    raise RuntimeError("Deferred queue cancellation or byte guard failed")
                if "PASS: repeated scan did not restore 404 links" not in text:
                    raise RuntimeError("Repeated scan verification missing")
                if any(counts[k] != v for k, v in {"source": 2, "first.bin": 1, "second.bin": 2,
                       "first.key": 1, "second.key": 1, "blocked.ts": 0}.items()):
                    raise RuntimeError("Unexpected retries, key fetch or segment count")
                print("PASS: two identity keys, one isolated retry, exact DASH ranges, no protected requests", flush=True)
                sample = root / "DiagnosticsSample.zip"
                with zipfile.ZipFile(sample) as z:
                    assert z.testzip() is None and set(z.namelist()) == {"Tide.txt", "events.jsonl"}
                    for f in z.namelist():
                        text = z.read(f).decode()
                        assert "DO-NOT-EXPORT" not in text and token not in text and "://" not in text
                    entries = [json.loads(line) for line in z.read("events.jsonl").splitlines()]
                    assert all(e["schema"] == 2 for e in entries)
                    denied = next(e for e in entries if e.get("code") == 403)
                    assert denied["fields"]["server.code"] == "10008" and denied["fields"]["query.w"] == "640"
                    assert denied["fields"]["header.x-request-id"] == "10F4A9120000ABCD"
                    trace = [e for e in entries if e["trace"] == denied["trace"]]
                    assert [e["event"] for e in trace if e["event"] in ("resolve","request","httpFailure","resolveRetry","response","resolved")] == [
                        "resolve","request","httpFailure","resolveRetry","request","response","resolved"]
                    assert counts["diagnostic.html"] == 2
                    for order, status in enumerate((403, 200), start=1):
                        pair = [e for e in trace if e.get("attempt") == order and e["category"] == "http"]
                        assert len(pair) == 2 and pair[-1]["fields"]["status"] == str(status)
                        assert pair[0]["fields"]["request_id"] == pair[1]["fields"]["request_id"]
                    other = next(e for e in entries if e["event"] == "httpFailure" and e.get("code") == 503)
                    task = [e for e in entries if e.get("task") == other["task"]]
                    assert all(any(e["event"] == kind for e in task) for kind in ("request", "retry", "completed"))
                    finished = next(e for e in task if e["event"] == "completed")
                    assert "failure" not in finished["fields"] and finished["fields"]["result"] == "local_saved"
                    assert "503" in finished["fields"]["previous_error"]
                    assert [e["fields"]["operation"] for e in task if e["event"] == "processing"] == [
                        "stream.assemble", "file.finalize"]
                    readable = z.read("Tide.txt").decode()
                    assert all("event_prefix=" + e["event_id"][:18] in readable and e["event_id"] not in readable for e in entries)
                    print("PASS: retry history separated from successful finalization, all TXT event prefixes cross-checked", flush=True)
                    assert len(reconnect_ids) == 2 and all(reconnect_ids)
                    tags = [uuid.UUID(marker).hex.upper()[:16] for marker in reconnect_ids]
                    calls = [e for e in entries if e["event"] == "request" and e["fields"]["stage"] == "download.main"]
                    assert [e["fields"]["generation_id"] for e in calls] == list(dict.fromkeys(tags))
                    assert len({e["task"] for e in calls}) == 1
                    recovered = [e for e in entries if e.get("task") == calls[0]["task"]]
                    assert sum(e["event"] == "completed" for e in recovered) == 1
                    assert not any(e["event"] in ("failed", "cancelled") for e in recovered)
                    retries = [e for e in recovered if e["event"] in ("retry", "recovery")]
                    assert len(retries) == len(calls) - 1
                    if len(calls) == 2:
                        assert retries[0]["fields"]["retry_source"] == "application"
                        assert any(e["event"] == "transportError" and e["fields"].get("error.domain") for e in recovered)
                    for replay in (e for e in recovered if e["event"] == "transportReplay"):
                        assert replay["fields"]["retry_source"] == "urlsession" and len(calls) == 1
                    print(f"PASS: forced loss before headers, 2 wire GETs, {len(calls)} URLSession submission(s), "
                          f"{len(retries)} application retries, 1 completion", flush=True)
                shutil.copyfile(sample, "out/DiagnosticsSample.zip")
                print("PASS: diagnostic ZIP CRC, JSONL, correlated request pairs, HTTP/transfer retry and redaction", flush=True)
                time.sleep(13)
                # Capture the existing UI. Do not relaunch the fixture or
                # repeat any downloads if the host's screenshot tool stalls.
                for attempt in range(2):
                    try:
                        simctl("io", device, "screenshot", "out/WebGallery.png")
                        if Path("out/WebGallery.png").stat().st_size > 84000:
                            break
                    except (OSError, subprocess.TimeoutExpired, RuntimeError):
                        if attempt:
                            raise
                    if attempt:
                        raise RuntimeError("Web preview did not appear in the simulator")
                    print("Waiting for the simulator screenshot service", flush=True)
                    time.sleep(3)
            finally:
                server.shutdown()
    finally:
        if root.is_dir() and not root.is_symlink():
            shutil.rmtree(root)


if __name__ == "__main__":
    try:
        test(*sys.argv[1:])
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"FAIL: web integration: {exc}", flush=True)
        sys.exit(1)
