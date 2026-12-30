#!/usr/bin/env python3
"""Register only the installed AI Desk stdio server via the official Mac CLIs."""
import argparse
from contextlib import contextmanager
from datetime import datetime
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile

NAME = "ai-desk"
HOME = Path.home()
APP = HOME / "Applications" / "AI Desk.app"
BINARY = APP / "Contents/MacOS/AIDesk"
SUPPORT = HOME / "Library/Application Support/AI Desk"


class Refused(Exception):
    """Messages here must never contain CLI output or config contents."""


def require(ok, message):
    if not ok:
        raise Refused(message)


def owned(path, directory=False):
    s = path.lstat()
    kind = stat.S_ISDIR(s.st_mode) if directory else stat.S_ISREG(s.st_mode) and s.st_nlink == 1
    require(kind and s.st_uid == os.getuid(), "路径类型、所有者或链接不符合要求，已停止。")
    return s


def verify_app(app):
    owned(app, True)
    for part in ("Contents", "Contents/MacOS"):
        owned(app / part, True)
    exe = app / "Contents/MacOS/AIDesk"
    owned(exe)
    plist = app / "Contents/Info.plist"
    owned(plist)
    info = plistlib.loads(plist.read_bytes())
    require(info.get("CFBundleIdentifier") == "local.aidesk.mac"
            and info.get("CFBundleExecutable") == "AIDesk"
            and os.access(exe, os.X_OK), "这不是目标 AI Desk 应用，已拒绝操作。")
    check = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", str(app)],
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
    require(check.returncode == 0, "AI Desk 签名验证失败，请重新构建。")


@contextmanager
def exclusive():
    os.umask(0o077)
    require(HOME.is_absolute(), "HOME 必须是绝对路径。")
    SUPPORT.mkdir(parents=True, mode=0o700, exist_ok=True)
    owned(SUPPORT, True)
    fd = os.open(SUPPORT, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def new_backup():
    root = SUPPORT / "Backups"
    root.mkdir(mode=0o700, exist_ok=True)
    require(owned(root, True).st_mode & 0o077 == 0, "Backups 目录需仅限本人访问。")
    folder = root / datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    folder.mkdir(mode=0o700)
    print("备份目录  ~/Library/Application Support/AI Desk/Backups/" + folder.name, flush=True)
    return folder


def config(client):
    if client == "codex":
        root = Path(os.environ.get("CODEX_HOME") or HOME / ".codex")
        path = root / "config.toml"
    else:
        root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or HOME)
        path = root / ".claude.json"
    require(root.is_absolute() and not root.is_symlink(), "配置目录应为真实绝对路径。")
    if root.exists():
        owned(root, True)
    return path


def snapshot(path):
    if not os.path.lexists(path):
        return None
    owned(path)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        return stream.read()


def invoke(client, *args, sandbox=None):
    command = shutil.which(client)
    require(command, "找不到 " + client + " 客户端。")
    env = dict(os.environ, NO_COLOR="1", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
               DISABLE_AUTOUPDATER="1", DISABLE_TELEMETRY="1")
    # Codex can rewrite unrelated TOML on add/remove. Never point it at the live file.
    if client == "codex":
        require(sandbox is not None, "Codex 需要隔离配置目录。")
        env.update(HOME=sandbox, CODEX_HOME=sandbox)
    return subprocess.run([command, "mcp", *args], cwd=sandbox or HOME, env=env, capture_output=True,
                          stdin=subprocess.DEVNULL, timeout=30)


def exact_json(pairs):
    out = {}
    for key, value in pairs:
        require(key not in out, "配置存在重复字段，已停止。")
        out[key] = value
    return out


def entry_exists(client, source):
    conflict = client + " 已有同名或非标准 ai-desk 配置，拒绝覆盖。"
    if client == "codex":
        with tempfile.TemporaryDirectory(prefix="aidesk-read-") as sandbox:
            if source is not None:
                (Path(sandbox) / "config.toml").write_bytes(source)
            result = invoke(client, "get", NAME, "--json", sandbox=sandbox)
        if result.returncode:
            require(result.returncode == 1 and b"No MCP server named 'ai-desk' found." in result.stderr,
                    "无法安全确认 Codex 中的服务状态。")
            return False
        data = json.loads(result.stdout, object_pairs_hook=exact_json)
        require(data.get("name") == NAME and data.get("enabled") is True, conflict)
        entry = data.get("transport")
    else:
        # "claude mcp get" can execute the named command. Inspect just the user entry instead.
        servers = {} if source is None else json.loads(source, object_pairs_hook=exact_json).get("mcpServers", {})
        require(isinstance(servers, dict), conflict)
        if NAME not in servers:
            return False
        entry = servers[NAME]
    require(isinstance(entry, dict) and entry.get("type") == "stdio"
            and entry.get("command") == str(BINARY) and entry.get("args") == ["--mcp", client.capitalize()]
            and not any(entry.get(key) for key in ("env", "env_vars", "cwd")), conflict)
    return True


def codex_candidate(old, remove):
    """Generate a canonical block in an empty CLI home. Keep other bytes opaque."""
    with tempfile.TemporaryDirectory(prefix="aidesk-generate-") as sandbox:
        result = invoke("codex", "add", NAME, "--", str(BINARY), "--mcp", "Codex", sandbox=sandbox)
        require(result.returncode == 0, "Codex 无法生成标准服务配置。")
        block = snapshot(Path(sandbox) / "config.toml")
    lines = (block or b"").splitlines()
    require(len(lines) == 3 and lines[0] == b"[mcp_servers.ai-desk]"
            and lines[1].startswith(b"command = ") and lines[2] == b'args = ["--mcp", "Codex"]'
            and block.endswith(b"\n"), "无法识别 Codex 生成的配置格式。")
    if remove:
        conflict = "Codex 的 ai-desk 配置并非唯一的标准块，已拒绝移除。"
        require(old and old.count(block) == 1, conflict)
        before, _, after = old.partition(block)
        require(not before or before.endswith(b"\n"), conflict)
        # An extra setting below the canonical lines still belongs to the same table.
        following = next((s.strip() for s in after.splitlines()
                          if s.strip() and not s.lstrip().startswith(b"#")), b"")
        require(not following or following.startswith(b"["), conflict)
        # Undo only our separator. Never join a following comment to the previous line.
        if before.endswith(b"\n\n") or (not after and before and not before.endswith(b"\r\n")):
            before = before[:-1]
        candidate = before + after
    else:
        candidate = (old + b"\n" if old else b"") + block
    require(entry_exists("codex", candidate) == (not remove), "Codex 候选配置未通过隔离验证。")
    return candidate


def identity(path):
    if not os.path.lexists(path):
        return None
    s = owned(path)
    return s.st_dev, s.st_ino, stat.S_IMODE(s.st_mode)


def write_codex(path, old, original, candidate):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    owned(path.parent, True)
    mode = original[2] if original else 0o600
    require(mode & 0o200 and not mode & 0o7022, "Codex 配置权限不安全或只读，未修改。")
    with tempfile.TemporaryDirectory(prefix=".ai-desk-", dir=str(path.parent)) as folder:
        staged = Path(folder) / "config.toml"
        with staged.open("xb") as out:
            out.write(candidate)
            out.flush()
            os.fchmod(out.fileno(), mode)
            os.fsync(out.fileno())
        require(snapshot(path) == old and identity(path) == original, "Codex 配置或权限已变化，已停止。")
        os.replace(staged, path)


def change_claude(remove):
    if remove:
        result = invoke("claude", "remove", "--scope", "user", NAME)
    else:
        result = invoke("claude", "add", "--scope", "user", "--transport", "stdio",
                        NAME, "--", str(BINARY), "--mcp", "Claude")
    require(result.returncode == 0, "Claude 客户端未能完成修改，请检查备份。")


def configure(clients, remove=False, check=False):
    if not remove and not check:
        verify_app(APP)
    pending = []
    for client in clients:
        require(shutil.which(client), "找不到 " + client + " 客户端。")
        path = config(client)
        original = identity(path)
        old = snapshot(path)
        exists = entry_exists(client, old)
        if check or exists != remove:
            print(client + (" 已接入" if exists else " 未接入"))
        else:
            candidate = codex_candidate(old, remove) if client == "codex" else None
            pending.append((client, path, old, original, candidate))
    if not pending:
        return
    directory = new_backup()
    for client, path, old, original, candidate in pending:
        name = client + (path.suffix if old is not None else ".absent")
        with (directory / name).open("xb") as out:
            if old is not None:
                out.write(old)
            out.flush()
            os.fsync(out.fileno())
    for client, path, old, original, candidate in pending:
        require(snapshot(path) == old and identity(path) == original, client + " 配置已被其他程序修改，已停止。")
        if client == "codex":
            write_codex(path, old, original, candidate)
        else:
            change_claude(remove)
        new = snapshot(path)
        require(client != "codex" or new == candidate, "Codex 配置写后内容核对失败。")
        require((remove or new is not None) and entry_exists(client, new) == (not remove),
                client + " 写后核对失败，请检查备份。")
        print(client + (" 已移除 ai-desk" if remove else " 已接入 ai-desk"), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="接入、检查或移除本机 AI Desk MCP 服务。")
    parser.add_argument("--client", type=str.lower, choices=("both", "codex", "claude"), default="both")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--remove", action="store_true")
    mode.add_argument("--check", action="store_true")
    options = parser.parse_args()
    selected = ["codex", "claude"] if options.client == "both" else [options.client]
    try:
        with exclusive():
            configure(selected, options.remove, options.check)
    except Refused as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
    except Exception:
        print("无法完成操作。请核对应用、配置文件或客户端状态，并运行 --check 检查各项结果。", file=sys.stderr)
        sys.exit(1)
