#!/usr/bin/env python3
"""Offline tests for fetch-singer.py, with a few small files standing in for the 3 GB.

    python3 scripts/test_fetch_singer.py                    # run the tests
    python3 scripts/test_fetch_singer.py --stand-in DIR     # only write the stand-in files and
                                                            # their lock, for test-singer-cli.sh

The stand-in Python is a shell script that answers the installer's four calls. The real
environment is only built by a real `neomusic singer fetch`.
"""
import hashlib
import importlib.util
import io
import json
import os
import re
import shutil
import sys
import tarfile
import tempfile
import threading
import unittest
import wave
import zipfile
from contextlib import redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("fetch_singer", Path(__file__).with_name("fetch-singer.py"))
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)

PLATFORMS = ["macos-arm64", "linux-x86_64", "linux-arm64"]
WEIGHTS = bytes(range(256)) * 12000  # 3 MB: several blocks, so a download can be cut off
CODE = {"LICENSE": b"Apache", "cli/inference.py": b"# sing\n", "example/audio/en_prompt.mp3": b"ID3",
        "soulxsinger/config/soulxsinger.yaml": b"audio:\n", "soulxsinger/utils/phoneme/phone_set.json": b"[]"}
FAKE_PYTHON = """#!/bin/sh
# Called as: python3 -I -m venv DIR | -I -m pip install ... | -I -c CODE ARGS...
case "$3" in
  venv) mkdir -p "$4/bin" && ln -s "$0" "$4/bin/python" ;;
  pip) ;;
  *) for last; do :; done
     case "$last" in
       *.wav) cp "$(dirname "$0")/../../python/demo.wav" "$last" ;;
       *) echo "%s" ;;
     esac ;;
esac
"""


def tar_of(files, links={}):
    """A tar.gz of `files` (name to bytes) and symbolic `links` (name to target)."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as tar:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), 0o755
            tar.addfile(info, io.BytesIO(data))
        for name, target in links.items():
            info = tarfile.TarInfo(name)
            info.type, info.linkname, info.mode = tarfile.SYMTYPE, target, 0o777
            tar.addfile(info)
    return out.getvalue()


def stand_in(folder, base, sounds=fetch.WORD_SOUNDS, version="1"):
    """Write the files to `folder` and return a lock that finds them under the URL `base`."""
    folder.mkdir(parents=True, exist_ok=True)

    def item(file, data, **more):
        (folder / file).write_bytes(data)
        return {"file": file, "url": f"{base}/{file}", "size": len(data), "sha256": hashlib.sha256(data).hexdigest(), **more}

    demo = io.BytesIO()
    with wave.open(demo, "wb") as w:
        w.setnchannels(1), w.setsampwidth(2), w.setframerate(24000)
        w.writeframes(b"\0\0" * 121440)  # 5.06 s, as the demo voice's score describes
    # The link is one of real Python's: relative, from a folder beside its target's.
    python = tar_of({"python/bin/python3": (FAKE_PYTHON % sounds).encode(), "python/demo.wav": demo.getvalue(),
                     "python/share/terminfo/a/adm1178": b"terminal"},
                    {"python/share/terminfo/1/1178": "../a/adm1178"})
    words = io.BytesIO()
    with zipfile.ZipFile(words, "w") as z:
        z.writestr("cmudict/cmudict", "LIGHTS")
    code = item("code.tar.gz", tar_of({"SoulX-Singer-abc/" + n: d for n, d in {**CODE, "webui.py": b"no"}.items()}),
                prefix="SoulX-Singer-abc/", files={n: hashlib.sha256(d).hexdigest() for n, d in CODE.items()})
    return {
        "python_version": "3.12", "model": item("model.pt", WEIGHTS), "code": code,
        "python": {p: item(f"python-{version}.tar.gz", python) for p in PLATFORMS},
        "packages": [item(f"{n}-{version}-py3-none-any.whl", (n + version).encode(), name=n, version=version, platforms=PLATFORMS)
                     for n in ("setuptools", "torch")],
        "language_data": [item("cmudict.zip", words.getvalue(), folder="corpora")],
        "demo_voice": {"source": "example/audio/en_prompt.mp3", "start": 5.22, "seconds": 5.06, "rate": 24000},
    }


class Server(ThreadingHTTPServer):
    """Serves a folder with byte ranges. `cut[name]`: close the connection after that many bytes, once."""
    daemon_threads = True

    def __init__(self, folder):
        super().__init__(("127.0.0.1", 0), Handler)
        self.folder, self.cut, self.asked, self.ranges = folder, {}, [], True
        self.sized = True  # GitHub sends the code archive without its length
        self.held, self.release = None, threading.Event()  # a file to send only after release


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        name, wanted = self.path[1:], self.headers.get("Range")
        self.server.asked.append((name, wanted))
        try:
            data = (self.server.folder / name).read_bytes()
        except OSError:
            return self.send_error(404)
        if name == self.server.held:
            self.server.release.wait(20)
        start = int(re.fullmatch(r"bytes=(\d+)-", wanted).group(1)) if wanted and self.server.ranges else 0
        self.send_response(206 if start else 200)
        if start:
            self.send_header("Content-Range", f"bytes {start}-{len(data) - 1}/{len(data)}")
        if self.server.sized:
            self.send_header("Content-Length", str(len(data) - start))
        self.end_headers()
        try:
            self.wfile.write(data[start:self.server.cut.pop(name, len(data))])
        except OSError:  # the installer stopped listening
            pass

    def log_message(self, *args):
        pass


class FetchSingerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.home = self.tmp / "data" / "soulx-singer"
        self.server = Server(self.tmp / "web")
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.base = f"http://127.0.0.1:{self.server.server_port}"
        self.lock = stand_in(self.server.folder, self.base)
        for name, value in [("supported_platform", lambda lock: "macos-arm64"), ("PAUSE", 0)]:
            patcher = patch.object(fetch, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def fetch(self, archive_dir=None, offline=False):
        """Run it as a new process would, and return (what it printed, what it asked the server for)."""
        fetch._digests.clear()
        self.server.asked.clear()
        out = io.StringIO()
        with redirect_stdout(out):
            fetch.install(self.lock, self.home, archive_dir, offline)
        return out.getvalue(), sorted(name for name, _ in self.server.asked)

    def refused(self, **options):
        with self.assertRaises(SystemExit) as stopped:
            self.fetch(**options)
        return str(stopped.exception)

    def assert_whole(self):
        repo = self.home / "SoulX-Singer"
        self.assertEqual((repo / "pretrained_models/SoulX-Singer/model.pt").read_bytes(), WEIGHTS)
        for name, data in CODE.items():
            self.assertEqual((repo / name).read_bytes(), data)
        self.assertTrue((self.home / "venv/bin/python").is_file())
        self.assertTrue((self.home / "venv/nltk_data/corpora/cmudict/cmudict").is_file())
        link = (self.home / "venv").resolve().parent / "python/share/terminfo/1/1178"
        self.assertEqual((link.is_symlink(), link.read_bytes()), (True, b"terminal"))
        voice = self.home / "voices/english-demo"
        self.assertEqual((voice / "voice.neomusic").read_bytes(), fetch.DEMO_SCORE.read_bytes())
        with wave.open(str(voice / "voice.wav")) as w:
            self.assertEqual(w.getnframes(), 121440)

    def test_first_run_installs_and_a_second_changes_nothing(self):
        text, asked = self.fetch()
        self.assert_whole()
        self.assertEqual(asked, sorted(p.name for p in self.server.folder.iterdir()))
        self.assertLess(text.index("To download:"), text.index("100%"))
        self.assertIn("the model's weights", text)
        self.assertTrue((self.home / fetch.MARKER).is_file())
        self.assertFalse((self.home / "SoulX-Singer/webui.py").exists())
        before = fetch.tree(self.home)
        text, asked = self.fetch()
        self.assertEqual((asked, fetch.tree(self.home)), ([], before))
        self.assertIn("Already installed", text)

    def test_damaged_and_missing_files_are_repaired_from_the_downloads(self):
        self.fetch()
        (self.home / "venv/nltk_data/corpora/cmudict/cmudict").write_text("damaged")
        (self.home / "SoulX-Singer/cli/inference.py").unlink()
        (self.home / "SoulX-Singer/pretrained_models/SoulX-Singer/model.pt").unlink()
        (self.home / "voices/english-demo/voice.wav").write_bytes(b"")
        self.assertEqual(self.fetch(offline=True)[1], [])
        self.assert_whole()

    def test_damaged_weights_are_downloaded_again(self):
        self.fetch()
        # The installed file and the download are one file with two names, so both are damaged.
        with open(self.home / "SoulX-Singer/pretrained_models/SoulX-Singer/model.pt", "r+b") as f:
            f.write(b"damaged")
        self.assertEqual(self.fetch()[1], ["model.pt"])
        self.assert_whole()

    def test_a_dropped_connection_continues_where_it_stopped(self):
        self.server.cut["model.pt"] = 2_000_000
        self.fetch()
        self.assertEqual([r for n, r in self.server.asked if n == "model.pt"], [None, "bytes=2000000-"])
        self.assert_whole()

    def test_a_stopped_run_continues_where_it_stopped(self):
        for ranges in (True, False):  # with a server that can, and one that sends everything again
            shutil.rmtree(self.home, ignore_errors=True)
            self.server.ranges = ranges
            (self.home / "downloads").mkdir(parents=True)
            (self.home / fetch.MARKER).write_text("x")
            (self.home / "downloads/model.pt.part").write_bytes(WEIGHTS[:1_000_000])
            self.fetch()
            self.assertEqual([r for n, r in self.server.asked if n == "model.pt"], ["bytes=1000000-"])
            self.assert_whole()

    def test_a_damaged_partial_download_starts_over(self):
        (self.home / "downloads").mkdir(parents=True)
        (self.home / fetch.MARKER).write_text("x")
        (self.home / "downloads/model.pt.part").write_bytes(b"x" * 1_000_000)
        self.fetch()
        self.assertEqual([r for n, r in self.server.asked if n == "model.pt"], ["bytes=1000000-", None])
        self.assert_whole()

    def test_a_file_that_is_not_the_locked_one_is_never_installed(self):
        (self.server.folder / "model.pt").write_bytes(WEIGHTS[::-1])
        self.assertIn("SHA-256", self.refused())
        self.assertFalse((self.home / "downloads/model.pt").exists())
        self.assertFalse((self.home / "SoulX-Singer").exists())

    def test_a_missing_file_on_the_server_stops_at_once(self):
        (self.server.folder / "model.pt").unlink()
        self.assertIn("404", self.refused())
        self.assertEqual([n for n, _ in self.server.asked].count("model.pt"), 1)

    def test_the_code_archive_may_be_rebuilt_but_its_files_may_not_change(self):
        named = {"SoulX-Singer-abc/" + n: d for n, d in CODE.items()}
        (self.server.folder / "code.tar.gz").write_bytes(tar_of(dict(reversed(list(named.items())))))
        self.fetch()
        self.assert_whole()
        shutil.rmtree(self.home)
        (self.server.folder / "code.tar.gz").write_bytes(tar_of({**named, "SoulX-Singer-abc/cli/inference.py": b"other"}))
        self.assertIn("cli/inference.py", self.refused())

    def test_a_cut_off_code_archive_is_downloaded_again(self):
        self.server.sized = False  # so nothing but the archive itself shows that it was cut off
        self.server.cut["code.tar.gz"] = 100
        self.assertEqual(self.fetch()[1].count("code.tar.gz"), 2)
        self.assert_whole()
        # One kept by an earlier run is replaced too, but only in a folder of ours.
        cache = self.tmp / "cache"
        cache.mkdir()
        for archives in (self.home / "downloads", cache):
            shutil.rmtree(self.home / "SoulX-Singer/cli")
            (archives / "code.tar.gz").write_bytes((self.server.folder / "code.tar.gz").read_bytes()[:100])
            if archives == cache:
                self.assertIn("move it away", self.refused(archive_dir=cache))
                self.assertEqual((cache / "code.tar.gz").stat().st_size, 100)
            else:
                self.assertEqual(self.fetch()[1], ["code.tar.gz"])
                self.assert_whole()

    def test_an_error_does_not_wait_for_the_weights(self):
        (self.server.folder / "torch-1-py3-none-any.whl").unlink()
        self.server.held = "model.pt"
        told = threading.Event()
        real = fetch.as_completed

        def watched(futures):
            for done in real(futures):
                if done.exception():
                    told.set()
                    self.assertFalse(self.server.release.is_set(), "the error came after the weights")
                    self.server.release.set()
                yield done

        with patch.object(fetch, "as_completed", watched):
            self.assertIn("404", self.refused())
        self.assertTrue(told.is_set())

    def test_a_moved_or_copied_singer_gets_a_new_environment(self):
        self.fetch()
        first = self.home
        copy, moved = self.tmp / "copy", self.tmp / "moved"
        shutil.copytree(first, copy, symlinks=True)  # its links lead to the first, which works for now
        first.rename(moved)                          # its links lead nowhere
        for self.home in (copy, moved):
            text, asked = self.fetch(offline=True)
            self.assertIn("Building the Python environment", text)
            self.assertEqual(asked, [])
            self.assert_whole()
            self.assertIn(self.home.resolve(), (self.home / "venv/bin/python").resolve().parents)
            self.assertIn("Already installed", self.fetch(offline=True)[0])

    def test_offline_names_what_is_missing(self):
        message = self.refused(offline=True)
        self.assertIn("model.pt", message)
        self.assertEqual(self.server.asked, [])

    def test_an_archive_folder_is_used_and_left_as_it_was(self):
        cache = self.tmp / "cache"
        cache.mkdir()
        (cache / "model.pt").write_bytes(WEIGHTS)
        (cache / "mine.txt").write_text("keep")
        self.assertNotIn("model.pt", self.fetch(archive_dir=cache)[1])
        self.assert_whole()
        self.assertEqual((cache / "mine.txt").read_text(), "keep")
        self.assertFalse((self.home / "downloads").exists())
        # Someone else's model.pt is reported, not deleted.
        shutil.rmtree(self.home)
        (cache / "model.pt").write_bytes(b"another model")
        self.assertIn("move it away", self.refused(archive_dir=cache))
        self.assertEqual((cache / "model.pt").read_bytes(), b"another model")

    def test_a_folder_that_is_not_ours_is_left_alone(self):
        self.home.mkdir(parents=True)
        (self.home / "precious.txt").write_text("keep")
        self.assertIn("refusing non-empty folder", self.refused())
        by_hand = self.home / "SoulX-Singer/pretrained_models/SoulX-Singer"
        by_hand.mkdir(parents=True)
        self.assertIn("--archive-dir", self.refused())
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), ["SoulX-Singer", "precious.txt"])
        self.assertEqual(self.server.asked, [])

    def test_a_full_disk_stops_before_downloading(self):
        with patch.object(fetch.shutil, "disk_usage", lambda path: SimpleNamespace(free=1000)):
            self.assertIn("not enough space", self.refused())
        self.assertEqual(self.server.asked, [])

    def test_an_archive_that_reaches_outside_its_folder_is_not_unpacked(self):
        for files, links in (({"../out": b"x"}, {}), ({"/out": b"x"}, {}), ({"a/in": b"x"}, {"a/b/up": "../../../out"}),
                             ({"in": b"x"}, {"up": "/etc"})):
            archive, folder = self.tmp / "bad.tar.gz", self.tmp / "unpacked"
            archive.write_bytes(tar_of(files, links))
            with self.assertRaises(SystemExit) as stopped:
                fetch.unpack(archive, folder)
            self.assertIn("would land outside", str(stopped.exception))
            self.assertFalse(folder.exists())

    def test_offline_repair_restores_executable_python(self):
        self.fetch()
        python = self.home / "venv/bin/python"
        python.chmod(0o644)
        output, asked = self.fetch(offline=True)
        self.assertEqual(asked, [])
        self.assertNotIn("Already installed", output)
        self.assertTrue(os.access(python, os.X_OK))

    def test_upgrade_from_the_original_directory_layout(self):
        self.fetch()
        current = (self.home / ".singer-current").resolve()
        env = (self.home / "venv").resolve().parent
        for name in fetch.PUBLIC_PARTS:
            public = self.home / name
            public.unlink()
            if name == "venv":
                public.symlink_to(Path(env.name) / "venv")
            else:
                (current / name).rename(public)
        (self.home / ".singer-current").unlink()
        shutil.rmtree(current)
        self.lock = stand_in(self.server.folder, self.base, version="2")
        self.fetch()
        self.assert_whole()
        self.assertTrue(os.access(self.home / "venv/bin/python", os.X_OK))

    def test_a_new_version_replaces_the_old_one_only_when_it_works(self):
        self.fetch()
        old = (self.home / "venv").resolve()
        before = fetch.tree(self.home / "SoulX-Singer")
        with patch.dict(CODE, {"cli/inference.py": b"# changed code"}), patch.dict(
            globals(), {"WEIGHTS": WEIGHTS[::-1]}
        ):
            self.lock = stand_in(self.server.folder, self.base, sounds="broken", version="2")
        self.assertIn("testing the new environment failed", self.refused())
        self.assertEqual(fetch.tree(self.home / "SoulX-Singer"), before)
        self.assertEqual((self.home / "venv").resolve(), old)
        self.assertTrue((old / "bin/python").is_file())
        self.lock = stand_in(self.server.folder, self.base, version="3")
        self.fetch()
        self.assert_whole()
        self.assertNotEqual((self.home / "venv").resolve(), old)
        self.assertEqual(len(list(self.home.glob("env-*"))), 1)
        self.assertEqual([p.name for p in (self.home / "downloads").glob("torch*")], ["torch-3-py3-none-any.whl"])


class LockTests(unittest.TestCase):
    """The committed lock, without the network."""

    def setUp(self):
        self.lock = json.loads(fetch.LOCK.read_text())

    def test_macos_minimum_is_checked_before_claiming_the_install_folder(self):
        lock = json.loads(fetch.LOCK.read_text())
        with tempfile.TemporaryDirectory() as folder, patch.object(fetch, "this_platform", return_value="macos-arm64"):
            home = Path(folder) / "singer"
            with patch.object(fetch.platform, "mac_ver", return_value=("13.6.9", (), "")):
                with self.assertRaisesRegex(SystemExit, "macOS 14 or later"):
                    fetch.install(lock, home, None, False)
            self.assertFalse(home.exists())
            with patch.object(fetch.platform, "mac_ver", return_value=("14.0", (), "")):
                self.assertEqual(fetch.supported_platform(lock), "macos-arm64")

    def test_every_file_is_pinned_to_a_server_version_and_sum(self):
        lock = self.lock
        items = [lock["model"], lock["code"], *lock["python"].values(), *lock["packages"], *lock["language_data"]]
        for item in items:
            self.assertRegex(item["url"], r"^https://")
            self.assertRegex(item["sha256"], r"^[0-9a-f]{64}$")
            self.assertGreater(item["size"], 0)
            self.assertEqual(Path(item["file"]).name, item["file"])
        self.assertEqual(len({i["file"] for i in items}), len(items))

    def test_every_system_gets_every_package(self):
        self.assertEqual(sorted(self.lock["python"]), sorted(PLATFORMS))
        names = {p: sorted(i["name"] for i in self.lock["packages"] if p in i["platforms"]) for p in PLATFORMS}
        self.assertEqual(names["macos-arm64"], names["linux-x86_64"])
        self.assertEqual(names["linux-arm64"], names["linux-x86_64"])
        self.assertTrue({"torch", "setuptools", "pyworld-prebuilt", "soxr"} <= set(names["macos-arm64"]))
        self.assertEqual(len(set(names["macos-arm64"])), len(names["macos-arm64"]))

    def test_the_demo_voice_is_as_long_as_its_score(self):
        self.assertIn(self.lock["demo_voice"]["source"], self.lock["code"]["files"])
        self.assertEqual(self.lock["demo_voice"]["seconds"], 5.06)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--stand-in"]:
        web = Path(sys.argv[2]).resolve()
        (web / "singer.lock.json").write_text(json.dumps(stand_in(web, web.as_uri())))
    else:
        unittest.main()
