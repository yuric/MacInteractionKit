"""Build the test app, exercise its local events and verify the complete wire batch."""
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import threading

root = Path(__file__).resolve().parent
args = ["--scratch-path", os.environ["BUILD_ROOT"]] if "BUILD_ROOT" in os.environ else []
build = ["swift", "build", *args, "-j", "4", "-Xswiftc", "-warnings-as-errors"]
subprocess.run(build, cwd=root, check=True)
bin_dir = Path(subprocess.check_output(build + ["--show-bin-path"], cwd=root, text=True).strip())
received = []


class Receiver(BaseHTTPRequestHandler):
    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        if self.path != "/v1/interactions" or not 0 < size <= 65536:
            self.send_error(400)
            return
        received.append(json.loads(self.rfile.read(size)))
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


with HTTPServer(("127.0.0.1", 0), Receiver) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        result = subprocess.run([bin_dir / "CaptureCheck", str(server.server_port)],
                                capture_output=True, cwd=root, text=True, timeout=20)
    finally:
        server.shutdown()

if result.returncode:
    raise SystemExit(result.stderr[:2200])
events = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
assert events and received == [events], "Expected exactly the same events in order"
assert "PRIVATE" not in json.dumps(received)
assert events[0]["catalog"] == ["board", "reports"]
assert [e["controls"] for e in events if e["kind"] == "controlsChanged"] == [
    ["reports.export", "task.start"], ["task.start"]]
assert any(e.get("control") == "reports.export" and e["kind"] == "pointerDown" for e in events)
print(result.stdout.strip().splitlines()[-1])
print(f"PASS. The app sent all {len(events)} synthetic events in one matching loopback batch.")
