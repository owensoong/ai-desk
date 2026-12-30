"""Read-only foreground audit for a trusted command producing one public JSON object.

    python3 -B Tests/ui.py -- python3 -B Tests/test_mac.py

The child may include an internal _targetPids list. Only aggregate counts leave
the observer. No event taps, screen capture, permissions or GUI activation.
"""
import ctypes as C
import json
import math
import os
import signal
import subprocess
import sys
import time
from collections import Counter
from functools import lru_cache

PTR, INT, NSINT = C.c_void_p, C.c_int, C.c_ssize_t
CALLBACK = C.CFUNCTYPE(None, PTR, PTR, PTR)
INTERVAL = 0.012
MAX_OUTPUT = 1024 * 1024


class Point(C.Structure):
    _fields_ = [("x", C.c_double), ("y", C.c_double)]


def bind(lib, name, result, *args):
    fn = getattr(lib, name)
    fn.restype, fn.argtypes = result, args
    return fn


class Observation:
    """The system frameworks are sufficient on a clean Mac without PyObjC."""

    def __init__(self, stats):
        self.stats = stats
        self.targets, self.detected, self.seen = set(), set(), set()
        self.front, self.activations = Counter(), Counter()
        self.previous = None
        self.objc = C.CDLL("/usr/lib/libobjc.A.dylib")
        self.appkit = C.CDLL("/System/Library/Frameworks/AppKit.framework/AppKit")
        foundation = C.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        proc = C.CDLL("/usr/lib/libproc.dylib")
        self.pid_name = bind(proc, "proc_name", INT, INT, PTR, C.c_uint32)
        self.pid_path = bind(proc, "proc_pidpath", INT, INT, PTR, C.c_uint32)
        self.cls = bind(self.objc, "objc_getClass", PTR, C.c_char_p)
        self.sel = lru_cache(None)(bind(self.objc, "sel_registerName", PTR, C.c_char_p))
        self.msg = C.cast(self.objc.objc_msgSend, PTR).value
        self.mode = PTR.in_dll(foundation, "kCFRunLoopDefaultMode").value
        self.run = bind(foundation, "CFRunLoopRunInMode", INT, PTR, C.c_double, C.c_bool)
        self.pool = self.send(self.cls(b"NSAutoreleasePool"), b"new")
        self.workspace = self.send(self.cls(b"NSWorkspace"), b"sharedWorkspace")
        self.center = self.send(self.workspace, b"notificationCenter")
        self.board = self.send(self.cls(b"NSPasteboard"), b"generalPasteboard")
        self.mouse = self.cls(b"NSEvent")
        if not all((self.workspace, self.center, self.board, self.mouse)):
            raise RuntimeError("no_desktop")
        self.observer = None

    @lru_cache(None)
    def sender(self, result, *types):
        return C.CFUNCTYPE(result, PTR, PTR, *types)(self.msg)

    def send(self, obj, selector, result=PTR, *args):
        return self.sender(result, *(kind for kind, value in args))(
            obj, self.sel(selector), *(value for kind, value in args))

    def identify(self, app, force=False):
        pid = self.send(app, b"processIdentifier", INT) if app else 0
        if pid <= 0:
            return 0
        if pid in self.seen and not force:
            return pid
        self.seen.add(pid)
        # Compare the executable basename only. Never retain paths, app names or titles.
        exe = self.send(app, b"executableURL")
        base = self.send(exe, b"lastPathComponent") if exe else None
        name = self.send(base, b"UTF8String", C.c_char_p) if base else None
        buf = C.create_string_buffer(4096)
        if (name == b"AIDesk"
            or (self.pid_name(pid, buf, len(buf)) > 0 and buf.value == b"AIDesk")
            or (self.pid_path(pid, buf, len(buf)) > 0 and os.path.basename(buf.value) == b"AIDesk")):
            self.detected.add(pid)
        return pid

    def inventory(self):
        apps = self.send(self.workspace, b"runningApplications")
        for i in range(self.send(apps, b"count", NSINT)):
            self.identify(self.send(apps, b"objectAtIndex:", PTR, (NSINT, i)))

    def subscribe(self):
        # An Objective-C observer keeps activation notifications independent of polling.
        allocate = bind(self.objc, "objc_allocateClassPair", PTR, PTR, C.c_char_p, C.c_size_t)
        add = bind(self.objc, "class_addMethod", C.c_bool, PTR, PTR, CALLBACK, C.c_char_p)
        register = bind(self.objc, "objc_registerClassPair", None, PTR)
        key = PTR.in_dll(self.appkit, "NSWorkspaceApplicationKey").value
        activated = PTR.in_dll(self.appkit, "NSWorkspaceDidActivateApplicationNotification").value
        launched = PTR.in_dll(self.appkit, "NSWorkspaceDidLaunchApplicationNotification").value
        on_activate = self.sel(b"activated:")
        on_launch = self.sel(b"launched:")

        @CALLBACK
        def notify(_, selector, note):
            try:
                info = self.send(note, b"userInfo")
                pid = self.identify(self.send(info, b"objectForKey:", PTR, (PTR, key)), force=True)
                if selector == on_activate:
                    self.stats["activation_notifications"] += 1
                    if pid:
                        self.activations[pid] += 1
                    else:
                        self.stats["unknown_activation_notifications"] += 1
            except Exception:
                self.stats["notification_errors"] += 1

        self.callback = notify  # keep the implementation alive through deregistration
        klass = allocate(self.cls(b"NSObject"), ("DeskWatch_%x" % id(self)).encode(), 0)
        if not klass or not all(add(klass, method, notify, b"v@:@") for method in (on_activate, on_launch)):
            raise RuntimeError("observer_unavailable")
        register(klass)
        self.observer = self.send(klass, b"new")
        for event, method in ((activated, on_activate), (launched, on_launch)):
            self.send(self.center, b"addObserver:selector:name:object:", None,
                      (PTR, self.observer), (PTR, method), (PTR, event), (PTR, None))
        self.inventory()

    def sample(self, wait=0):
        pool = self.send(self.cls(b"NSAutoreleasePool"), b"new")
        try:
            if wait:
                self.run(self.mode, wait, False)
            now = time.monotonic()
            pid = self.identify(self.send(self.workspace, b"frontmostApplication"))
            version = self.send(self.board, b"changeCount", NSINT)
            pos = self.send(self.mouse, b"mouseLocation", Point)
            if pid:
                self.front[pid] += 1
            else:
                self.stats["foreground_misses"] += 1
            self.stats["samples"] += 1
            if self.previous:
                then, previous_pid, previous_version, previous_pos = self.previous
                gap = (now - then) * 1000
                dist = math.hypot(pos.x - previous_pos.x, pos.y - previous_pos.y)
                self.stats["max_gap_ms"] = max(self.stats["max_gap_ms"], round(gap, 2))
                self.stats["foreground_changes"] += int(bool(pid and previous_pid and pid != previous_pid))
                self.stats["pointer_changes"] += int(dist > 0)
                self.stats["large_pointer_steps"] += int(dist >= 300 and gap <= 40)
                self.stats["clipboard_changes"] += int(version != previous_version)
            self.previous = now, pid, version, pos
        finally:
            self.send(pool, b"drain", None)

    def finish(self):
        if self.observer:
            self.send(self.center, b"removeObserver:", None, (PTR, self.observer))
            self.send(self.observer, b"release", None)
        self.send(self.pool, b"drain", None)
        self.targets.update(self.detected)
        self.stats["aidesk_pid_count"] = len(self.detected)
        self.stats["target_pid_count"] = len(self.targets)
        self.stats["target_foreground_samples"] = sum(self.front[p] for p in self.targets)
        self.stats["target_activation_notifications"] = sum(self.activations[p] for p in self.targets)


def redact(obj):
    if isinstance(obj, list):
        return [redact(v) for v in obj]
    if isinstance(obj, dict):
        return {k: redact(v) for k, v in obj.items() if not k.casefold().endswith(("pid", "pids"))}
    return obj


def parse(data, targets):
    lines = bytes(data).strip().splitlines()
    if len(lines) != 1:
        raise ValueError("expected_one_line")
    obj = json.loads(lines[0])
    if not isinstance(obj, dict):
        raise ValueError("expected_object")
    declared = obj.pop("_targetPids", [])
    if not isinstance(declared, list) or any(type(p) is not int or not 0 < p < 2**31 for p in declared):
        raise ValueError("invalid_target_list")
    targets.update(declared)
    return redact(obj)


def watch(command, stats):
    timeout = float(os.environ.get("AI_DESK_WATCH_TIMEOUT", "180"))
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError("invalid_timeout")
    observer = Observation(stats)
    child = None
    start = time.monotonic()
    try:
        observer.subscribe()
        observer.sample()
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, start_new_session=True)
        observer.targets.add(child.pid)
        fd = child.stdout.fileno()
        os.set_blocking(fd, False)
        data = bytearray()
        while True:
            if time.monotonic() - start > timeout:
                raise TimeoutError
            observer.sample(INTERVAL)
            exited = child.poll() is not None
            try:
                chunk = os.read(fd, 65536)
            except BlockingIOError:
                chunk = b""
            if not chunk and exited:
                break
            data.extend(chunk)
            if len(data) > MAX_OUTPUT:
                raise ValueError("excessive_output")
        result = parse(data, observer.targets)
        for _ in range(10):  # deliver queued launch and activation notifications
            observer.sample(INTERVAL)
        observer.inventory()
        return result
    finally:
        if child is not None:
            if child.poll() is None:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            child.wait()
            child.stdout.close()
            stats["child_exit"] = child.returncode
        observer.finish()
        stats["elapsed_ms"] = round((time.monotonic() - start) * 1000)


def main():
    stats = dict.fromkeys(("samples", "max_gap_ms", "foreground_changes", "foreground_misses",
                           "pointer_changes", "large_pointer_steps", "clipboard_changes",
                           "activation_notifications", "unknown_activation_notifications",
                           "notification_errors", "target_foreground_samples",
                           "target_activation_notifications", "target_pid_count", "aidesk_pid_count"), 0)
    report = {"ok": False, "result": None, "monitor": stats,
              "limits": "Counts only. The child, declared targets and detected AIDesk executables "
                        "are checked for foreground use. Other changes are unattributed. "
                        "Large steps are >=300 pt within 40 ms. No keystrokes, clipboard text or "
                        "control-level focus are observed. Sampling can miss brief changes."}
    try:
        if sys.platform != "darwin" or len(sys.argv) < 3 or sys.argv[1] != "--":
            raise ValueError("expected_macos_command")
        result = watch(sys.argv[2:], stats)
        report["result"] = result
        if stats["target_foreground_samples"] or stats["target_activation_notifications"]:
            report["error"] = "target_became_foreground"
        elif stats["notification_errors"] or stats["foreground_misses"] == stats["samples"]:
            report["error"] = "incomplete_observation"
        elif stats["child_exit"] != 0 or result.get("ok", True) is not True:
            report["error"] = "child_failed"
        else:
            report["ok"] = True
    except (Exception, KeyboardInterrupt) as exc:
        # Never print command arguments, subprocess stderr, malformed input or private paths.
        report["error"] = type(exc).__name__
    print(json.dumps(report, separators=(",", ":")))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
