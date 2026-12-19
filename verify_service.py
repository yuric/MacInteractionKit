"""Verify the public SwiftUI modifier against two local HTTP origins."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hashlib
import json
import math
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import threading
import time

from Service.kit.validation import parse_batch, parse_frame

root = Path(__file__).resolve().parent
args = ["--scratch-path", os.environ["BUILD_ROOT"]] if "BUILD_ROOT" in os.environ else []
build = ["swift", "build", *args, "-j", "4", "-Xswiftc", "-warnings-as-errors"]
subprocess.run(build, cwd=root, check=True)
bin_dir = Path(subprocess.check_output(build + ["--show-bin-path"], cwd=root, text=True).strip())
received = []
images = []
lock = threading.Lock()


class Receiver(BaseHTTPRequestHandler):
    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 128 * 1024:
            self.send_error(400)
            return
        data = self.rfile.read(size)
        parse_batch(data)
        body = json.loads(data)
        auth = self.headers.get("Authorization")
        port = self.server.server_port
        last_event = body["events"][-1]
        marker = None
        with lock:
            origin_attempts = sum(1 for item in received if item[0] == port)
            attempts = sum(1 for item in received if item[0] == port and item[2] == auth)
            received.append((port, self.path, auth, self.headers.get("Content-Type"), self.headers.get("Cookie"), body))
        if port == first.server_port:
            marker = f"original-entry-{origin_attempts + 1}"
        elif auth == success_key and last_event["kind"] == "sectionLeft" and last_event["sequence"] == 44:
            marker = "approved-close"
        elif auth in visual_keys and last_event["kind"] == "sectionLeft":
            marker = visual_keys[auth][0]
        elif auth == custom_key and last_event["kind"] == "sectionLeft":
            marker = "custom-batch"
        elif auth == timing_key and attempts < 4:
            marker = ["timing-entry", "timing-checkpoint", "timing-left", "timing-resumed"][attempts]

        if auth == redirect_key:
            marker = "redirect-request-received"
            self.send_response(307)
            self.send_header("Location", f"http://127.0.0.1:{first.server_port}/never")
        elif auth == withdrawn_key:
            (receipts / "withdrawn-request-received").touch()
            time.sleep(0.8)
            self.send_response(429)
        elif port == second.server_port and auth == success_key and attempts == 0:
            self.send_response(429)
            self.send_header("Set-Cookie", "should_not_send=x; Path=/")
        else:
            self.send_response(204)
        try:
            self.end_headers()
        except BrokenPipeError:
            # The revocation case deliberately cancels its in-flight request.
            return
        if marker:
            (receipts / marker).touch()

    def do_PUT(self):
        size = int(self.headers.get("Content-Length", "0"))
        route = re.fullmatch(r"/v1/frames/([0-9a-f]{64})", self.path)
        if not route or not 0 < size <= 1_048_576:
            self.send_error(400)
            return
        data = self.rfile.read(size)
        sha = route[1]
        assert hashlib.sha256(data).hexdigest() == sha and data[:3] == b"\xff\xd8\xff"
        size = parse_frame(sha, data)
        auth = self.headers.get("Authorization")
        with lock:
            images.append((self.server.server_port, sha, auth, self.headers.get("Content-Type"),
                           self.headers.get("Cookie"), self.headers.get("Origin"), list(size)))
        self.send_response(204)
        self.end_headers()
        if auth in frame_receipts:
            (receipts / frame_receipts[auth]).touch()

    def log_message(self, *args):
        pass


original_key = "Bearer mik_" + "a" * 32
success_key = "Bearer mik_" + "b" * 32
redirect_key = "Bearer mik_" + "c" * 32
withdrawn_key = "Bearer mik_" + "d" * 32
timing_key = "Bearer mik_" + "e" * 32
visual_keys = {
    "Bearer mik_" + "f" * 32: ("swiftui-visual", "connected.action"),
    "Bearer mik_" + "g" * 32: ("appkit-visual", "native.save"),
}
custom_key = "Bearer mik_" + "h" * 32
frame_receipts = {key: test + "-frame" for key, (test, _) in visual_keys.items()} | {custom_key: "custom-frame"}
with TemporaryDirectory(prefix="mik-check-") as marker_dir, \
        ThreadingHTTPServer(("127.0.0.1", 0), Receiver) as first, \
        ThreadingHTTPServer(("127.0.0.1", 0), Receiver) as second:
    receipts = Path(marker_dir)
    for server in (first, second):
        threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        result = subprocess.run([bin_dir / "CaptureCheck", "--connected", str(first.server_port), str(second.server_port),
                                 receipts],
                                capture_output=True, cwd=root, text=True, timeout=25)
    finally:
        first.shutdown()
        second.shutdown()

if result.returncode:
    raise SystemExit(result.stderr[:2400])
assert all(path == "/v1/batch" for _, path, *_ in received), "Wrong route or redirected request"
assert all(content_type == "application/json" and cookie is None for _, _, _, content_type, cookie, _ in received)
assert "PRIVATE" not in json.dumps(received)
original = [item for item in received if item[0] == first.server_port]
assert [item[2] for item in original] == [original_key, original_key, success_key]
assert [[event["kind"] for event in item[-1]["events"]] for item in original] == [["sectionEntered"]] * 3
assert len({item[-1]["events"][0]["recording"] for item in original}) == 3
direct = [item for item in received if item[0] == second.server_port]
assert {item[2] for item in direct} == {success_key, redirect_key, withdrawn_key, timing_key, custom_key, *visual_keys}
for key in (redirect_key, withdrawn_key):
    assert [[event["kind"] for event in item[-1]["events"]] for item in direct if item[2] == key] == [["sectionEntered"]]
successful = [item[-1]["events"] for item in direct if item[2] == success_key]
assert successful[0] == successful[1], "Retry changed the batch"
events = [event for batch in successful[1:] for event in batch]
assert [event["kind"] for event in events] == [
    "sectionEntered", "pointerDown", "sectionLeft", "sectionEntered", "pointerDown", "outcome",
    "sectionLeft", "sectionEntered",
] + ["pointerDown"] * 42 + ["sectionLeft"]
assert [event["section"] for event in events] == ["board"] * 3 + ["reports"] * 48
assert events[0]["catalog"] == ["board", "reports"]
assert events[1]["control"] == "connected.action"
assert events[5]["control"] == "connected.confirmed"
assert [event["sequence"] for event in events] == list(range(1, 8)) + list(range(1, 45))
assert events[0]["recording"] != events[7]["recording"]
timing = [event for item in direct if item[2] == timing_key for event in item[-1]["events"]]
assert all(event["section"] == "app" for event in timing)
assert [event["kind"] for event in timing] == [
    "sectionEntered", "sectionTime", "sectionLeft", "sectionEntered",
]
assert timing[0]["catalog"] == ["app"]
assert timing[0]["recording"] == timing[1]["recording"] == timing[2]["recording"]
assert [event["sequence"] for event in timing[:4]] == [1, 2, 3, 1]
for event in timing[1:3]:
    assert 0 < event["activeMS"] == event["keyWindowMS"]
assert timing[1]["keyWindowMS"] + timing[2]["keyWindowMS"] < timing[2]["elapsedMS"]


def check_screenshots(key, rows, viewport):
    """Each uploaded image belongs to a frame event of the same key, sized as it claims."""
    shots = [e for e in rows if e["kind"] == "frame"]
    uploads = {sha: size for _, sha, auth, *_, size in images if auth == key}
    assert shots and uploads and {e["frame"] for e in shots} >= uploads.keys()
    for shot in shots:
        assert shot["viewport"] == [math.ceil(value) for value in viewport]
        assert uploads.get(shot["frame"], shot["pixels"]) == shot["pixels"]
    assert any(shot["frame"] in uploads for shot in shots)


assert all(port == second.server_port and content_type == "image/jpeg" and cookie is None and origin is None
           for port, _, _, content_type, cookie, origin, _ in images), "Frame upload escaped its origin or headers"
assert {auth for _, _, auth, *_ in images} == {custom_key, *visual_keys}, "Screenshots without opt-in"
assert not any(event["kind"] == "frame" for _, _, auth, *_, body in received
               if auth not in frame_receipts for event in body["events"])
for key, (test, name) in visual_keys.items():
    rows = [r for item in direct if item[2] == key for r in item[-1]["events"]]
    assert [e["sequence"] for e in rows] == list(range(1, len(rows) + 1))
    assert rows[0]["kind"] == "sectionEntered" and rows[-1]["kind"] == "sectionLeft"
    assert not any(e["kind"] == "movement" for e in rows)
    click, = (e for e in rows if e["kind"] == "pointerDown")
    assert click["control"] == name
    layouts = [e for e in rows if e["kind"] == "layout" and e["sequence"] < click["sequence"]]
    assert layouts and layouts[-1]["viewport"] == click["viewport"]
    target, = (n for n in layouts[-1]["nodes"] if n.get("id") == name)
    x, y, width, height = target["rect"]
    px, py = click["point"]
    assert x <= px < x + width and y <= py < y + height
    if test == "appkit-visual":
        assert [e["control"] for e in rows if e["kind"] == "outcome"] == ["save.done"]
    check_screenshots(key, rows, click["viewport"])
    print("PASS.", test, "sent the clicked control at its real viewport position and a matching screenshot.")
custom = [r for item in direct if item[2] == custom_key for r in item[-1]["events"]]
assert [e["sequence"] for e in custom] == list(range(1, len(custom) + 1))
assert {e["app"] for e in custom} == {"leverage"}
assert custom[0]["kind"] == "sectionEntered" and custom[-1]["kind"] == "sectionLeft"
click, = (e for e in custom if e["kind"] == "pointerDown")
check_screenshots(custom_key, custom, click["viewport"])
print("PASS. A custom transport uploaded its screenshot with frameRequest and the app's own key.")
print(result.stdout.strip())
print("PASS. Consent, key and host switches, pause, focus timing, retry, cancellation, cookies and redirects.")
