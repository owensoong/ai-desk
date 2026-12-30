"""Offline Mac acceptance suite. Only a new disposable profile and loopback are used."""
import argparse
import contextlib
import hashlib
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

PROJECT = Path(__file__).resolve().parent.parent
SCRIPT = Path(__file__).resolve().parent
INSTALLED = Path.home() / "Applications/AI Desk.app/Contents/MacOS/AIDesk"
BUILT = PROJECT / "build/AI Desk.app/Contents/MacOS/AIDesk"


class Site(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.headers.get("host") != "127.0.0.1:%d" % self.server.server_port:
            self.server.escaped = True
            self.send_error(400)
            return
        if self.path in ("/offsite","/slow-redirect"):
            if self.path == "/slow-redirect":
                time.sleep(0.45)
            self.send_response(302)
            self.send_header("Location", "http://localhost:%d/wrong" % self.server.server_port)
            try:
                self.end_headers()
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        login = self.path == "/login"
        self.send_response(200)
        if login:
            self.send_header("Set-Cookie", "demo=offline; Path=/; HttpOnly; SameSite=Lax")
        cookie = "member-a" if self.headers.get("Cookie") == "demo=offline" else "visitor-b"
        html = """<!doctype html><html><head><meta charset="UTF-8"><title>Local storage</title></head>
        <body><main><p>%s %s</p><p id="test"></p><p>Cookie: fake-opaque-value</p><textarea></textarea></main>
        <script>%s
        document.querySelector('#test').textContent = localStorage.getItem('test') === 'local' ? 'storage-ok' : 'no-storage'
        </script></body></html>""" % ("local-login" if login else "local-check",cookie,
                                   "localStorage.setItem('test','local');" if login else "")
        data = html.encode()
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)


def require(check, reason):
    if not check:
        raise RuntimeError(reason)


def run_json(command, timeout=50):
    result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=timeout)
    try:
        data = json.loads(result.stdout)
    except ValueError:
        raise RuntimeError("Invalid test output (code %d)" % result.returncode)
    if result.returncode or data.get("ok") is not True:
        public = data.get("result") or data
        raise RuntimeError("Failed: " + str(public.get("error", "test")) + " " +
                           str(public.get("stage", "")) + " " + str(public.get("check", "")))
    return data


def once(binary, render, require_ax):
    py = [sys.executable, "-B"]
    wrapper = py + [str(SCRIPT / "ui.py"), "--"]
    with contextlib.ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(dir="/private/tmp",prefix="ai-desk-full-")))
        root.chmod(0o700)
        server = stack.enter_context(http.server.ThreadingHTTPServer(("127.0.0.1",0),Site))
        server.escaped = False
        worker = threading.Thread(target=server.serve_forever,kwargs={"poll_interval":0.05},daemon=True)
        worker.start()
        stack.callback(server.shutdown)
        command = [str(binary),"--background","--test-root",str(root),"--self-test","--test-port",str(server.server_port)]
        if render:
            command.append("--render")
        checks = run_json(wrapper + command)
        result = checks["result"]
        for key in ("isolated","cookie_boundary","resumed_draft","native_note","user_reclaim","pause",
                    "disconnect","site_boundary","overview","drag_import","note_clone","space_configured",
                    "pending_redirect_stop","creator_retained","typing_target_retained","local_focus_guard","marked_text_retained"):
            require(result.get(key) is True, "missing " + key)
        require(not server.escaped,"offsite load")
        require(result["active"] == 0 and result["space_switched"] is False,"UI activated")
        if require_ax:
            require(result["native_fixture"].get("tested") is True,"AX permission missing")
        if render:
            render.mkdir(parents=True,exist_ok=True)
            for name in ("start","browser","note","compact","overview"):
                data = (root/(name+".png")).read_bytes()
                require(data.startswith(b"\x89PNG") and len(data)>8000,"missing capture")
                (render/(name+".png")).write_bytes(data)
        clients = run_json(wrapper + py + [str(SCRIPT / "client_test.py"),str(binary),"--watch"])
        require(clients["result"]["bridge_version"] == "0.4.0", "MCP version")
        require(clients["result"]["tools"] == 18 and clients["result"]["isolation"] is True, "MCP coverage")
        return dict(core=checks,mcp=clients)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("binary", nargs="?", type=Path,
                   default=Path(os.environ.get("AI_DESK_BIN",BUILT if BUILT.exists() else INSTALLED)))
    p.add_argument("--rounds", type=int, choices=range(1,11), default=1)
    p.add_argument("--render",type=Path)
    p.add_argument("--require-ax",action="store_true")
    args=p.parse_args()
    report={"ok":False,"rounds":[]}
    try:
        binary=args.binary.resolve(strict=True)
        require(binary.name=="AIDesk" and binary.parts[-3:-1]==("Contents","MacOS"),"unexpected binary path")
        subprocess.run(["/usr/bin/codesign","--verify","--strict","--deep",str(binary.parents[2])],
                       check=True,capture_output=True,timeout=10)
        report.update(sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),signature=True)
        start=time.monotonic()
        for i in range(args.rounds):
            report["rounds"].append(once(binary,args.render if i==0 else None,args.require_ax))
        all_checks=[c for r in report["rounds"] for c in r.values()]
        report["counts"]={k:sum(c["monitor"][k] for c in all_checks) for k in
                          ("samples","target_foreground_samples","target_activation_notifications",
                           "clipboard_changes","pointer_changes","large_pointer_steps")}
        report["counts"].update(calls=sum(c["result"].get("calls",c["result"].get("actions",0)) for c in all_checks),
            denials=sum(c["result"].get("expected_denials",c["result"].get("denials",0)) for c in all_checks))
        report.update(ok=True,elapsed=round(time.monotonic()-start,2))
    except Exception as error:
        report["error"]=str(error) if type(error) is RuntimeError else type(error).__name__
    print(json.dumps(report,ensure_ascii=False,separators=(",",":")))
    return int(not report["ok"])


if __name__=="__main__":
    raise SystemExit(main())
