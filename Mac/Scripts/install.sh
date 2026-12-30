#!/bin/bash
# Install a signed AI Desk bundle without launching it or changing MCP settings.
set -euo pipefail
umask 077
scripts="$(cd -P -- "$(dirname -- "$0")" && pwd)"
exec python3 -I -B - "$scripts" "$@" <<'PY'
from pathlib import Path
import ctypes
import os
import subprocess
import sys
import tempfile

scripts = Path(sys.argv[1])
sys.path.insert(0, str(scripts))
from connect import APP, BINARY, Refused, exclusive, new_backup, owned, require, verify_app


def check_running():
    # A client may keep its stateless stdio bridge open for the life of the
    # editor. It holds no UI or documents. Leave that process alone. Refuse
    # every other process (especially a live desktop) or an ambiguous probe.
    check = subprocess.run(["/usr/sbin/lsof", "-n", "-P", "-t", str(BINARY)],
                           capture_output=True, timeout=15)
    if check.returncode == 1 and not check.stdout and not check.stderr:
        return
    require(check.returncode == 0 and check.stdout and not check.stderr,
            "无法确认运行状态，请退出 AI Desk 后再试。")
    allowed = {str(BINARY) + " --mcp " + key for key in ("Codex", "Claude", "MCP")}
    for pid in check.stdout.decode("ascii").splitlines():
        require(pid.isdecimal(), "无法确认使用状态。")
        proc = subprocess.run(["/bin/ps", "-ww", "-p", pid, "-o", "command="],
                              capture_output=True, timeout=5)
        require(proc.returncode == 0 and proc.stdout.decode().strip() in allowed,
                "AI Desk 正在运行。请保存文稿，从菜单栏退出 AI Desk 后再安装。")


def swap(one, two):
    # Darwin's RENAME_SWAP. The app path always exists even while an editor
    # still has an already-open, protocol-compatible bridge mapped into memory.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    require(rename(os.fsencode(one), os.fsencode(two), 0x00000002) == 0,
            "未能在同一文件系统中交换安装包，原应用已保留。")


def install(folder):
    staged = folder / APP.name
    if len(sys.argv) == 3:
        source = Path(sys.argv[2]).absolute()
        verify_app(source)
        if source == APP:
            print("当前 AI Desk 已通过验证。")
            return
        require(APP not in source.parents and source not in APP.parents, "源与目标位置重叠，已拒绝安装。")
        subprocess.run(["/usr/bin/ditto", str(source), str(staged)], check=True)
    else:
        subprocess.run([str(scripts / "build.sh"), str(folder)], check=True)
    verify_app(staged)
    if os.path.lexists(APP):
        verify_app(APP)
        check_running()
        old = new_backup() / APP.name
        require(old.parent.stat().st_dev == APP.stat().st_dev, "备份位置不在同一磁盘。")
        swap(staged, APP)
        try:
            verify_app(APP)
            staged.rename(old)
        except Exception:
            swap(staged, APP)
            raise
    else:
        require(not os.path.lexists(APP), "目标位置已变化，停止安装。")
        staged.rename(APP)
        try:
            verify_app(APP)
        except Exception:
            APP.rename(staged)
            raise
    print("签名已验证，已安装到 ~/Applications/AI Desk.app。")
    print("如需接入客户端，运行 python3 -B Scripts/connect.py。")


try:
    require(len(sys.argv) in (2, 3), "用法：Scripts/install.sh [已构建的 AI Desk.app 路径]")
    with exclusive():
        APP.parent.mkdir(mode=0o700, exist_ok=True)
        owned(APP.parent, True)
        with tempfile.TemporaryDirectory(prefix=".ai-desk-stage-", dir=str(APP.parent)) as scratch:
            install(Path(scratch))
except Refused as error:
    print(str(error), file=sys.stderr)
    sys.exit(1)
except Exception:
    print("安装未完成。请检查构建、现有应用与目录权限。", file=sys.stderr)
    sys.exit(1)
PY
