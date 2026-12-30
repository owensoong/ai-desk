"""Release integrity checks using only temporary fixtures."""
import struct
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from scripts import pack


ASSETS = ("dashboard.html", "dashboard.js", "desk.css", "manifest.json", "page.js",
          "worker.js", "icon16.png", "icon32.png", "icon48.png", "icon128.png")
TOKENS = (b"Microsoft.Windows.Common-Controls", b"asInvoker", b"local.aidesk.chrome",
          b"AI Desk for Windows", b"page.js", b"dashboard.html", b"worker.js")
METADATA = (".DS_Store", ".workflow", ".work/cache", "node_modules", "__MACOSX")
VERSION = "0.4.0"


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.zip = self.root / "release.zip"
        self.file = self.root / "payload"
        self.file.write_bytes(b"safe")
        self.file.chmod(0o644)

    def test_reproducible_archive(self):
        script = self.root / "run"
        script.write_bytes(b"#!/bin/sh\n")
        script.chmod(0o755)
        entries = {"run": script, "docs/file": self.file}
        pack.pack(self.zip, entries)
        with zipfile.ZipFile(self.zip) as archive:
            self.assertIsNone(archive.testzip())
            self.assertEqual(archive.namelist(), ["docs/file", "run"])
            for info, mode in zip(archive.infolist(), [0o100644, 0o100755]):
                self.assertEqual(info.date_time, (2026, 1, 1, 0, 0, 0))
                self.assertEqual(info.create_system, 3)
                self.assertEqual(info.external_attr >> 16, mode)
                self.assertEqual(archive.read(info), entries[info.filename].read_bytes())
        other = self.root / "other.zip"
        pack.pack(other, dict(reversed(list(entries.items()))))
        self.assertEqual(other.read_bytes(), self.zip.read_bytes())
        with self.assertRaises(FileExistsError):
            pack.pack(self.zip, entries)

    def test_unsafe_names(self):
        for name in (*METADATA, "../escape", "a/../b", "/absolute", r"..\escape",
                     "prefix/" + "Users/person", "C:" + r"\Users\person", "bad\0name"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                pack.pack(self.zip, {name: self.file})
            self.zip.unlink(missing_ok=True)

    def test_symlink_and_directory(self):
        link = self.root / "link"
        link.symlink_to(self.file)
        for source in (link, self.root):
            with self.subTest(source=source), self.assertRaisesRegex(ValueError, "regular file"):
                pack.pack(self.zip, {"file": source})
            self.zip.unlink(missing_ok=True)

    def test_payload_leaks(self):
        paths = (str(Path.home()), "/" + "Users/person", "C:" + r"\Users\person")
        for marker in (*METADATA, *paths):
            for codec in ("utf-8", "utf-16le"):
                with self.subTest(marker=marker, codec=codec):
                    self.file.write_bytes(b"prefix" + marker.encode(codec) + b"suffix")
                    with self.assertRaises(ValueError):
                        pack.pack(self.zip, {"safe.txt": self.file})
                    self.zip.unlink(missing_ok=True)

    def test_release_references(self):
        self.file.write_bytes(b"node_modules/\n.workflow/\n")
        pack.pack(self.zip, {".gitignore": self.file}, reviewed_source=True)
        self.file.write_bytes(str(Path.home()).encode())
        with self.assertRaisesRegex(ValueError, "local home"):
            pack.pack(self.root / "bad.zip", {".gitignore": self.file}, reviewed_source=True)

        key = "AI Desk.app/Contents/_CodeSignature/CodeResources"
        rule = rb"<key>^(.*/)?\.DS_Store$</key>"
        self.file.write_bytes(rule)
        pack.pack(self.root / "signed.zip", {key: self.file})
        self.file.write_bytes(rule + b"cache/.DS_Store")
        with self.assertRaisesRegex(ValueError, "local metadata"):
            pack.pack(self.root / "dirty.zip", {key: self.file})

    def test_tracked_extension_paths(self):
        names = ["extension/" + name for name in ASSETS]
        with patch.object(pack.subprocess, "check_output") as git:
            git.return_value = ("\0".join(names) + "\0").encode()
            self.assertEqual(pack.extension_files(self.root),
                             {n: self.root / "extension" / n for n in ASSETS})
            git.assert_called_once_with(["git", "ls-files", "-z", "--", "extension/"],
                                        cwd=self.root)
            for bad in (names[:-1], names + ["extension/extra"],
                        names + ["extension/nested/page.js"],
                        names[:-1] + ["extension/nested/icon128.png"]):
                git.return_value = ("\0".join(bad) + "\0").encode()
                with self.subTest(paths=bad), self.assertRaises(ValueError):
                    pack.extension_files(self.root)


class EmbeddedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "extension").mkdir()
        (self.root / "docs").mkdir()
        self.assets = {n: self.root / "extension" / n for n in ASSETS}
        self.sources = dict(self.assets)
        self.sources["setup.html"] = self.root / "docs/setup.html"
        for i, source in enumerate(self.sources.values()):
            source.write_bytes(f"<fixture-{i}>".encode())
        self.assets["manifest.json"].write_text('{"version":"0.4.0"}')
        self.data = b"\0".join(f.read_bytes() for f in self.sources.values())
        self.exe = self.root / "fixture.exe"

    def test_embedded(self):
        pack.check_embedded(self.data, self.assets, "test", self.root)
        for name in ("page.js", "setup.html"):
            for replacement in (b"", b"old contents"):
                data = self.data.replace(self.sources[name].read_bytes(), replacement)
                with self.subTest(name=name, replacement=replacement), self.assertRaisesRegex(
                        ValueError, "stale embedded asset test/" + name):
                    pack.check_embedded(data, self.assets, "test", self.root)

    def pe(self, machine=0x8664, subsystem=2, version=VERSION):
        pe = 0x80
        optional = pe + 24
        header = bytearray(512)
        header[:2] = b"MZ"
        struct.pack_into("<I", header, 60, pe)
        struct.pack_into("<4sHHIIIHH", header, pe, b"PE\0\0", machine, 1, 0, 0, 0, 240, 0x22)
        struct.pack_into("<H", header, optional, 0x20B)
        struct.pack_into("<H", header, optional + 68, subsystem)
        payload = b"\0".join((*TOKENS, self.data, version.encode("utf-16le")))
        struct.pack_into("<8sIIII", header, optional + 240, b".rsrc", len(payload),
                         4096, 512, 512)
        return bytes(header) + payload.ljust(512, b"\0")

    def test_both_gui_architectures(self):
        for arch, machine in (("amd64", 0x8664), ("arm64", 0xAA64)):
            with self.subTest(arch=arch):
                self.exe.write_bytes(self.pe(machine))
                pack.check_pe(self.exe, arch, self.assets, root=self.root)

    def test_invalid_pe(self):
        valid = self.pe()
        cases = [
            ("DOS header", b"MZ"),
            ("PE header", valid[:128]),
            ("PE32+", valid.replace(b"\x0b\x02", b"\x0b\x01", 1)),
            ("wrong architecture", self.pe(machine=0xAA64)),
            ("GUI subsystem", self.pe(subsystem=3)),
            ("Windows file version", self.pe(version="0.3.2")),
            ("stale embedded asset", valid.replace(self.assets["page.js"].read_bytes(), b"old")),
        ]
        cases.extend(("missing Windows resource " + t.decode(), valid.replace(t, b""))
                     for t in TOKENS)
        for reason, data in cases:
            with self.subTest(reason=reason), self.assertRaises(ValueError) as error:
                self.exe.write_bytes(data)
                pack.check_pe(self.exe, "amd64", self.assets, version=VERSION, root=self.root)
            self.assertIn(reason, str(error.exception))


if __name__ == "__main__":
    unittest.main()
