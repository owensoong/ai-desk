"""Offline two-client MCP regression against an AI Desk executable in a temporary test root."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import select
import socketserver
import stat
import subprocess
import tempfile
import threading
import time


TOOLS = {"desk_" + x for x in ("status", "open", "read", "act", "pause", "close")}
TOOLS.update({"chrome_" + x for x in ("tabs", "read", "review", "fill", "click", "press", "scroll",
                                      "navigate", "wait", "open_tab", "undo", "release")})


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=2)


class Client:
    def __init__(self, command, name, stack):
        self.p = subprocess.Popen([command[0], "--mcp", name, *command[1:]],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        stack.callback(stop, self.p)
        self.calls = self.denied = self.serial = 0

    def send(self, obj):
        self.p.stdin.write(json.dumps(obj, ensure_ascii=False).encode() + b"\n")
        self.p.stdin.flush()

    def rpc(self, method, params=None):
        self.serial += 1
        self.send({"jsonrpc": "2.0", "id": self.serial, "method": method, "params": params or {}})
        require(select.select([self.p.stdout], [], [], 32)[0], "MCP timeout")
        msg = json.loads(self.p.stdout.readline(2_097_152))
        require(msg.get("jsonrpc") == "2.0" and msg.get("id") == self.serial, "JSON-RPC envelope")
        require("result" in msg and "error" not in msg, "RPC error in " + method)
        return msg["result"]

    def initialize(self, version):
        hello = self.rpc("initialize", {"protocolVersion": version, "capabilities": {},
                                         "clientInfo": {"name": "offline-test", "version": "1.0"}})
        require(hello["protocolVersion"] == version and "tools" in hello["capabilities"], "handshake")
        self.version = hello["serverInfo"]["version"]
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        require(self.rpc("ping") == {}, "ping")
        require(self.rpc("resources/list")["resources"] == [], "unexpected resources")
        require(self.rpc("prompts/list")["prompts"] == [], "unexpected prompts")
        tools = self.rpc("tools/list")["tools"]
        require(len(tools) == 18 and {t["name"] for t in tools} == TOOLS, "tool inventory")
        self.serial += 1
        self.send({"jsonrpc":"2.0","method":"tools/call","id":self.serial,
                   "params":{"name":"chrome_read","arguments":{"tab":"example","waitMs":5001}}})
        require(select.select([self.p.stdout], [], [], 10)[0], "invalid call timeout")
        invalid = json.loads(self.p.stdout.readline(2_097_152))
        require(invalid.get("id") == self.serial and invalid.get("error",{}).get("code") == -32602,
                "invalid parameter must not close Chrome connection")
        chrome = self.rpc("tools/call", {"name": "chrome_tabs", "arguments": {}})
        require(json.loads(chrome["content"][0]["text"])["tabs"]==[], "Chrome test isolation")
        require(all(t["inputSchema"].get("additionalProperties") is False for t in tools), "open schema")

    def tool(self, action, *, deny=False, check_name="", **arguments):
        result = self.rpc("tools/call", {"name": "desk_" + action, "arguments": arguments})
        body = json.loads(result["content"][0]["text"])
        require(result.get("isError", False) is deny and body["ok"] is (not deny),
                ("expected denial for " if deny else "unexpected failure in ") +
                (check_name or action + " " + arguments.get("op", "")))
        if deny:
            require(bool(body.get("error")), "missing error explanation")
            require(not any(word in body["error"] for word in ("服务未运行", "请启动 AI Desk", "超时", "通信", "结果未知")),
                    "transport failure cannot count as a denied action")
            self.denied += 1
        self.calls += 1
        return body

    def end(self):
        self.p.stdin.close()
        require(self.p.wait(timeout=3) == 0, "MCP EOF failed")
        require(not self.p.stdout.read(1), "unexpected output after EOF")
        self.p.stdout.close()


# Synthetic values only. A local report can show that the page changed, never the fields' contents.
FIXTURE = """<!doctype html><meta charset="utf-8"><title>本地表单</title><h1>PAGE_TITLE</h1>
<p id="prior"></p><input id="ordinary" type="text" placeholder="地名"><button id="store">记录</button>
<button id="replace">替换输入栏</button><button id="protect">改为私密栏</button>
<div id="result"></div>
<input id="one" type="password" value="SYNTHETIC_PRIVATE_1">
<input id="two" autocomplete="one-time-code" type="text" value="SYNTHETIC_PRIVATE_2">
<input id="three" name="cc-number" type="text" value="SYNTHETIC_PRIVATE_3">
<input id="four" type="hidden" value="SYNTHETIC_PRIVATE_4">
<input id="five" type="file">
<div data-private><input id="six"><span>SYNTHETIC_PRIVATE_6</span></div>
<script>
const get = name => document.getElementById(name);
get('prior').textContent = 'local=' + (localStorage.getItem('fixture') || 'empty');
get('store').onclick = () => {
  const value = get('ordinary').value;
  localStorage.setItem('fixture',value);
  get('result').textContent = 'stored=' + value;
};
get('replace').onclick = () => {
  get('ordinary').replaceWith(get('ordinary').cloneNode());
  get('result').textContent = 'replaced';
};
get('protect').onclick = () => {
  const target = get('ordinary');
  target.type = 'password';
  target.value = 'SYNTHETIC_PRIVATE_7';
  target.oninput = () => { get('result').textContent = 'forbidden write'; };
  get('result').textContent = 'protected';
};
</script>"""


@contextlib.contextmanager
def fixture():
    prefix = "/" + secrets.token_hex(12)

    class Loopback(ThreadingHTTPServer):
        # HTTPServer normally asks getfqdn() for the server name. No DNS is needed here.
        def server_bind(self):
            socketserver.TCPServer.server_bind(self)
            self.server_name, self.server_port = self.server_address

    class Page(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            route = self.path.partition("?")[0]
            pages = {prefix + "/start": "PAGE_ONE", prefix + "/next": "PAGE_TWO"}
            if route not in pages or self.headers["Host"] != "127.0.0.1:" + str(self.server.server_port):
                self.send_error(404)
                return
            body = FIXTURE.replace("PAGE_TITLE", pages[route]).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; form-action 'none'")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with Loopback(("127.0.0.1", 0), Page) as http:
        worker = threading.Thread(target=http.serve_forever, args=(0.025,), daemon=True)
        worker.start()
        try:
            yield f"http://127.0.0.1:{http.server_port}" + prefix
        finally:
            http.shutdown()
            worker.join(timeout=2)


def check_local_web(a, b, report):
    report["stage"] = "loopback_open"
    with fixture() as base:
        targets = [c.tool("open", mode="isolated", kind="browser",
                          url=base + "/start?test=SYNTHETIC_PRIVATE_QUERY")["id"] for c in (a, b)]
        require(targets[0] != targets[1], "independent local pages")
        report["stage"] = "loopback_parallel"
        barrier = threading.Barrier(2, timeout=15)

        def exercise(client, page, marker):
            def read():
                snapshot = client.tool("read", id=page)
                refs = {c["id"]: c["ref"] for c in snapshot["controls"]}
                require(not set(refs).intersection(("one", "two", "three", "four", "five", "six")),
                        "sensitive or file control exposed")
                require("SYNTHETIC_PRIVATE" not in json.dumps(snapshot), "private marker exposed")
                return snapshot["text"], refs

            def act(op, **args):
                return client.tool("act", id=page, op=op, **args)

            initial, refs = read()
            require("PAGE_ONE" in initial and "local=empty" in initial, "nonempty temporary storage")
            barrier.wait()
            act("fill", ref=refs["ordinary"], value=marker)
            act("click", ref=read()[1]["store"])
            text, old = read()
            require("stored=" + marker in text, "normal input not committed")
            act("click", ref=old["replace"])
            act("fill", ref=old["ordinary"], value="replaced", deny=True, check_name="replaced reference")
            text, refs = read()
            require("replaced" in text, "local DOM replacement")
            act("click", ref=refs["protect"])
            act("fill", ref=refs["ordinary"], value="test", deny=True, check_name="newly protected input")
            text, refs = read()
            require("protected" in text and "ordinary" not in refs, "private field change")
            barrier.wait()
            act("reload")
            act("click", ref=refs["store"], deny=True, check_name="reference after reload")
            text, refs = read()
            require("PAGE_ONE" in text and "local=" + marker in text, "reload or storage isolation")
            act("navigate", url=base + "/next")
            act("fill", ref=refs["ordinary"], value="old page", deny=True, check_name="navigated reference")
            text, _ = read()
            require("PAGE_TWO" in text and "local=" + marker in text, "navigation or storage isolation")
            for url in ("file:///invalid", "javascript:void(0)", "ai-desk-invalid:noop"):
                act("navigate", url=url, deny=True, check_name="scheme " + url.split(":")[0])
            require("PAGE_TWO" in read()[0], "forbidden navigation changed page")
            client.tool("close", id=page)

        with ThreadPoolExecutor(max_workers=2) as pool:
            tasks = [pool.submit(exercise, c, target, marker)
                     for c, target, marker in zip((a, b), targets, ("湖边", "山顶"))]
            try:
                for job in as_completed(tasks):
                    job.result()
            finally:
                # Wake a waiting peer as soon as the originating assertion fails.
                barrier.abort()
    report.update(loopback_pages=2, parallel_windows=True, storage_isolation=True, normal_input=True,
                  sensitive_elements_filtered=True, protected_write_denied=True, reload_and_navigate=True,
                  replaced_ref_rejected=True, external_schemes_denied=True)


def check_boundaries(a, b, report):
    report["stage"] = "mode_validation"
    require(a.version == b.version == "0.4.0", "bridge version")
    cases = [
        {"mode": "isolated", "kind": "note", "code": "INVALID"},
        {"mode": "isolated", "kind": "note", "url": "desk:home"},
        {"mode": "isolated", "kind": "native"},
        {"mode": "isolated", "kind": "browser", "url": "ai-desk-invalid:noop"},
        {"mode": "resume", "url": "desk:home", "code": "INVALID"},
        {"mode": "resume", "title": "禁止", "code": "INVALID"},
        {"mode": "shared", "kind": "note", "code": "INVALID"},
        {"mode": "shared", "kind": "browser", "url": "desk:home", "code": "INVALID"},
    ]
    for i, args in enumerate(cases):
        a.tool("open", **args, deny=True, check_name=f"mode schema {i + 1}")
    report.update(mode_constraints=len(cases), bridge_version=a.version)


def run(binary, root, stack, pids, report):
    command = [str(binary), "--test-root", str(root)]
    a, b = (Client(command, name, stack) for name in ("Codex", "Claude"))
    pids.extend([a.p.pid, b.p.pid])
    report["stage"] = "handshake"
    a.initialize("2025-11-25")
    b.initialize("2025-06-18")
    endpoint = root / "agent.sock"
    require(not endpoint.exists(), "discovery should not launch UI")
    stopped = root / "manual-quit"
    stopped.touch(mode=0o600)
    refusal = a.tool("status", deny=True)
    require("已退出" in refusal.get("error", "") and not endpoint.exists(), "respect manual quit")
    stopped.unlink()
    report["manual_quit_respected"] = True
    report["stage"] = "background"
    app = subprocess.Popen([command[0], "--background", *command[1:]], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    stack.callback(stop, app)
    pids.append(app.pid)
    deadline = time.monotonic() + 12
    while not endpoint.exists() and time.monotonic() < deadline:
        require(app.poll() is None, "app exited during setup")
        time.sleep(0.04)
    info = endpoint.lstat()
    require(stat.S_ISSOCK(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and
            info.st_uid == os.geteuid(), "private socket")
    report["stage"] = "session_isolation"
    for client in (a, b):
        require(client.tool("status")["windows"] == [], "unexpected inherited target")
    a.tool("open", mode="resume", deny=True)
    b.tool("open", mode="shared", kind="browser", deny=True)
    a.tool("open", mode="resume", code="INVALID", deny=True)
    a.tool("open", mode="isolated", kind="browser", url="file:///invalid", deny=True)
    a.tool("open", mode="isolated", kind="browser", url="javascript:void(0)", deny=True)
    check_boundaries(a, b, report)
    report["stage"] = "session_isolation"
    first = a.tool("open", mode="isolated", kind="note", title="同名文稿")["id"]
    second = b.tool("open", mode="isolated", kind="note", title="同名文稿")["id"]
    require(first != second, "target ids")
    for client, mine, other in ((a, first, second), (b, second, first)):
        require([w["id"] for w in client.tool("status")["windows"]] == [mine], "session visibility")
        client.tool("read", id=other, deny=True)
        client.tool("act", id=other, op="write", value="禁止串写", deny=True)
        client.tool("close", id=other, deny=True)
        client.tool("pause", id=other, deny=True)
    report["stage"] = "notes"
    for op in ("save", "load", "chooseFile", "showUI", "approve", "resume", "screenshot"):
        a.tool("act", id=first, op=op, deny=True)
    report["private_operations_denied"] = True
    text = "中文草稿📝\n" + "跨进程" * 3000
    a.tool("act", id=first, op="write", value=text)
    a.tool("act", id=first, op="append", value="续写")
    b.tool("act", id=second, op="write", value="第二份")
    require(a.tool("read", id=first)["text"] == text + "续写", "Unicode write and append")
    require(b.tool("read", id=second)["text"] == "第二份", "second note isolation")
    a.tool("act", id=first, op="write", value="禁止", script="unsupported", deny=True)
    require(a.tool("pause", id=first)["state"] == "paused", "pause")
    a.tool("act", id=first, op="append", value="暂停时禁止", deny=True)
    a.tool("pause", id=first, deny=True)
    report["stage"] = "offline_web"
    page = b.tool("open", mode="isolated", kind="browser", url="desk:home")["id"]
    a.tool("read", id=page, deny=True)

    def ref(key):
        snapshot = b.tool("read", id=page)
        controls = [c["ref"] for c in snapshot["controls"] if c["id"] == key]
        require(len(controls) == 1, "missing unique control " + key)
        return controls[0]

    old, fresh = ref("topic"), ref("topic")
    require(old != fresh, "ref refresh")
    b.tool("act", id=page, op="fill", ref=old, value="过期引用", deny=True)
    title = "离线后台验证"
    b.tool("act", id=page, op="fill", ref=fresh, value=title)
    b.tool("act", id=page, op="click", ref=ref("submit"))
    require(title in b.tool("read", id=page)["text"], "form result")
    require(b.tool("read", id=second)["text"] == "第二份", "unrelated note changed")
    b.tool("close", id=page)
    b.tool("read", id=page, deny=True)
    check_local_web(a, b, report)
    report["stage"] = "disconnect"
    a.end()
    require([item["id"] for item in b.tool("status")["windows"]] == [second], "peer disconnected")
    b.end()
    require(app.poll() is None, "service unexpectedly stopped")
    stop(app)
    report.update(ok=True, stage="complete", clients=2, tools=len(TOOLS), calls=a.calls + b.calls,
                  expected_denials=a.denied + b.denied, private_socket=True, isolation=True,
                  note_roundtrip=True, pause=True, offline_form=True, stale_ref_rejected=True, eof=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("executable", type=Path, help="Path to the AI Desk executable inside the .app bundle")
    parser.add_argument("--watch", action="store_true", help="Only for watch.py, which removes transient process ids")
    args = parser.parse_args()
    report = {"ok": False, "stage": "preflight"}
    pids = []
    try:
        executable = args.executable.resolve(strict=True)
        require(executable.is_file() and os.access(executable, os.X_OK), "executable required")
        with tempfile.TemporaryDirectory(prefix="ai-desk-mcp-", dir="/private/tmp") as root:
            os.chmod(root, 0o700)
            with contextlib.ExitStack() as stack:
                run(executable, Path(root), stack, pids, report)
    except (Exception, KeyboardInterrupt) as exc:
        report.update(ok=False, error=type(exc).__name__)
        trace = exc.__traceback__
        while trace is not None:
            if trace.tb_frame.f_code.co_filename == __file__:
                report["line"] = trace.tb_lineno
            trace = trace.tb_next
        if type(exc) is AssertionError:
            report["check"] = str(exc)
    if args.watch:
        report["_targetPids"] = pids
    print(json.dumps(report, separators=(",", ":")))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
