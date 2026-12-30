"""Create local release archives from reviewed inputs, never user application data."""
from pathlib import Path, PureWindowsPath
import argparse
import hashlib
import json
import os
import plistlib
import tempfile
import struct
import subprocess
import zipfile

ROOT = Path(__file__).resolve().parents[1]
METADATA = (".DS_Store", ".workflow", ".work/", "node_modules", "__MACOSX")


def release_version(root):
    return json.loads((root / "extension/manifest.json").read_text(encoding="utf-8"))["version"]


def require(test, reason):
    if not test:
        raise ValueError(reason)


def extension_files(root=None):
    root = ROOT if root is None else root
    tracked = subprocess.check_output(["git", "ls-files", "-z", "--", "extension/"], cwd=root)
    names = tracked.decode().split("\0")
    expected = {"dashboard.html","dashboard.js","desk.css","manifest.json","page.js","worker.js",
                "icon16.png","icon32.png","icon48.png","icon128.png"}
    require(sorted(filter(None, names)) == sorted("extension/" + name for name in expected),
            "review extension assets before publishing")
    return {name: root / "extension" / name for name in sorted(expected)}


def check_embedded(data, assets, label, root=None):
    root = ROOT if root is None else root
    for name, source in {**assets, "setup.html":root/"docs/setup.html"}.items():
        payload = source.read_bytes()
        require(payload and payload in data, "stale embedded asset " + label + "/" + name)


def check_pe(path, arch, assets, version=None, root=None):
    root = ROOT if root is None else root
    data = path.read_bytes()
    require(len(data) >= 64 and data[:2] == b"MZ", "DOS header")
    pe = struct.unpack_from("<I", data, 60)[0]
    require(pe >= 64 and pe + 24 + 70 <= len(data) and data[pe:pe+4] == b"PE\0\0", "PE header")
    machine = struct.unpack_from("<H", data, pe+4)[0]
    require(machine == {"amd64":0x8664, "arm64":0xAA64}[arch], "wrong architecture")
    optional = pe+24
    require(struct.unpack_from("<H", data, optional)[0] == 0x20b, "PE32+ expected")
    require(struct.unpack_from("<H", data, optional+68)[0] == 2, "GUI subsystem expected")
    for token in [b"Microsoft.Windows.Common-Controls", b"asInvoker", b"local.aidesk.chrome",
                  b"AI Desk for Windows", b"page.js", b"dashboard.html", b"worker.js"]:
        require(token in data, "missing Windows resource " + token.decode())
    check_embedded(data, assets, arch, root)
    if version is None:
        version = release_version(root)
    require(version.encode("utf-16le") in data, "missing Windows file version")
    print("PE OK", arch, "GUI, user-level manifest, Common Controls, Chrome assets")


def pack(path, entries, *, reviewed_source=False):
    home = str(Path.home())
    private_paths = (home, "/" + "Users/", "C:" + "\\Users\\")
    codecs = ("utf-8", "utf-16le")
    leaks = [value.encode(codec) for value in private_paths for codec in codecs]
    metadata = [value.encode(codec) for value in METADATA for codec in codecs]
    with zipfile.ZipFile(path, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=8) as archive:
        for key, source in sorted(entries.items()):
            require(source.is_file() and not source.is_symlink(), "regular file expected")
            require(key and not PureWindowsPath(key).anchor and "\\" not in key
                    and "\0" not in key and ".." not in key.split("/"), "unsafe path")
            require(all(x not in key for x in (*METADATA, *private_paths)), "local metadata")
            info = zipfile.ZipInfo(key, (2026, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = (0o100755 if os.access(source, os.X_OK) else 0o100644) << 16
            data = source.read_bytes()
            require(not any(x in data for x in leaks), "local home embedded " + key)
            # Tracked source includes ignore rules, build commands and these checks.
            if not reviewed_source:
                scan = data
                if key == "AI Desk.app/Contents/_CodeSignature/CodeResources":
                    # codesign writes this exclusion into its signed resource list.
                    scan = data.replace(rb"<key>^(.*/)?\.DS_Store$</key>", b"")
                require(not any(x in scan for x in metadata), "local metadata " + key)
            archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(path) as archive:
        require(archive.testzip() is None, "zip integrity")
    print("Archive OK", path.name, len(entries))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("candidate", type=Path)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    candidate, output = args.candidate.resolve(), args.output.resolve()
    require(not output.exists(), "output already exists")
    subprocess.run(["git","diff","--exit-code","HEAD","--quiet"],cwd=ROOT,check=True)
    version = release_version(ROOT)
    prefix = "AI-Desk-" + version
    assets = extension_files()
    for arch in ("amd64", "arm64"):
        check_pe(candidate / ("ai-desk-" + arch + ".exe"), arch, assets, version)
    app = candidate / "AI Desk.app"
    subprocess.run(["codesign", "--verify", "--strict", "--deep", str(app)], check=True)
    info = plistlib.loads((app/"Contents/Info.plist").read_bytes())
    require(info["CFBundleShortVersionString"] == version, "stale Mac application")
    with tempfile.TemporaryDirectory(prefix="ai-desk-peek-") as tmp:
        for arch in ("arm64", "x86_64"):
            part = Path(tmp)/arch
            subprocess.run(["lipo",str(app/"Contents/MacOS/ai-desk-chrome"),"-thin",arch,
                            "-output",str(part)],check=True)
            check_embedded(part.read_bytes(), assets, arch)
    output.mkdir(parents=True, exist_ok=False)
    pack(output / f"{prefix}-Chrome-extension.zip", assets)
    shared = {name: ROOT / name for name in ["LICENSE", "THIRD_PARTY_NOTICES.txt"]}
    shared["PRIVACY.md"] = ROOT / "docs/permissions.md"
    for arch, label in (("amd64", "x64"), ("arm64", "ARM64")):
        exe = candidate / ("ai-desk-" + arch + ".exe")
        pack(output / f"{prefix}-Windows-{label}.zip", {**shared, "AI Desk.exe":exe,
                                                        "START-HERE.txt":ROOT/"docs/windows.txt"})
    for file in ("AIDesk", "ai-desk-chrome"):
        arches = subprocess.check_output(["lipo", "-archs", str(app / "Contents/MacOS" / file)], text=True)
        require(set(arches.split()) == {"arm64", "x86_64"}, "missing slice")
    mac = {**shared, "START-HERE.txt":ROOT/"docs/mac.txt", "Install.command":ROOT/"Mac/Scripts/Install.command"}
    for name in ["install.sh", "connect.py"]:
        mac["Scripts/"+name] = ROOT / "Mac/Scripts" / name
    for f in app.rglob("*"):
        if f.is_file() and f.name != ".DS_Store":
            mac[f.relative_to(candidate).as_posix()] = f
    pack(output / f"{prefix}-macOS-Universal.zip", mac)

    # Source always comes from a reviewed commit, with no local Git history,
    # untracked workspace material, generated profiles or test logs.
    subprocess.run(["git","diff","--exit-code","HEAD","--quiet"],cwd=ROOT,check=True)
    tracked = subprocess.check_output(["git","ls-files","-z"],cwd=ROOT).decode().split("\0")
    files = {f"{prefix}/"+n:ROOT/n for n in tracked if n}
    pack(output / f"{prefix}-source.zip", files, reviewed_source=True)
    checks = "".join(hashlib.sha256(f.read_bytes()).hexdigest()+"  "+f.name+"\n" for f in sorted(output.glob("*.zip")))
    (output/"SHA256SUMS.txt").write_text(checks, encoding="utf-8")


if __name__ == "__main__":
    main()
