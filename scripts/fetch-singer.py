#!/usr/bin/env python3
"""Install the singer that `sung` voices use: SoulX-Singer, its own Python, and the demo voice.

    neomusic singer fetch                             # the usual way to run this
    python3 scripts/fetch-singer.py --home DIR        # from a checkout

Everything goes into one folder (HOME below):

    .neomusic-singer        marks the folder as made here; `neomusic singer clean` needs it
    downloads/              the files as downloaded (or in --archive-dir)
    env-ID/python, /venv    a pinned Python and the packages; ID changes with the versions
    venv                    a link to the env-ID/venv in use, where the voice runner looks
    SoulX-Singer/           the model's code and weights
    voices/english-demo/    a reference voice, ready for: sung "voices/english-demo"

scripts/singer.lock.json lists every file with its size and SHA-256, so nothing is chosen
here and nothing unexpected can be installed. Running this again checks every file and
repairs what is missing or damaged.

It must run on the python3 a Mac already has (3.9), with the standard library only.
"""
import argparse
import copy
import fcntl
import hashlib
import json
import os
import platform
import shutil
import ssl
import subprocess
import sys
import tarfile
import tempfile
import threading
import urllib.error
import urllib.request
import zipfile
import zlib
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOCK = Path(__file__).resolve().with_name("singer.lock.json")
DEMO_SCORE = ROOT / "examples" / "neomusic" / "voices" / "english-demo" / "voice.neomusic"
EXAMPLE = ROOT / "examples" / "neomusic" / "harbour-lights.neomusic"
MARKER = ".neomusic-singer"  # NeoMusic.Singer (Haskell) uses the same name
BLOCK = 1 << 20
PAUSE = 2.0  # seconds before a second attempt at a download; longer before each later one

# Run by the new environment. The first loads what a render loads, short of the weights,
# and needs the language data; the second cuts the passage the demo voice's score describes.
WORD_TEST = """
import sys
sys.path.insert(0, sys.argv[1])
import pyworld, soundfile, soxr
from cli.inference import build_model
from g2p_en import G2p
print(" ".join(G2p()("lights")))
"""
WORD_SOUNDS = "L AY1 T S"
CUT_VOICE = """
import sys
import soundfile, soxr
source, start, seconds, rate, out = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
sound, had = soundfile.read(source, always_2d=True)
sound = soxr.resample(sound.mean(axis=1), had, rate)
first = round(start * rate)
soundfile.write(out, sound[first:first + round(seconds * rate)], rate, subtype="PCM_16")
"""


def fail(message):
    raise SystemExit("singer fetch: " + message)


def unpack(archive, folder):
    """Unpack a tar archive whose files and links all stay inside `folder`.

    The archive is already the pinned one, sum checked. The check here is ours and
    not tarfile's "data" filter, because that filter in Python 3.10.12 and 3.11.4
    (Ubuntu 22.04's among them) reads a relative link as if it began at the top of
    the archive, and so refuses Python's own `share/terminfo/1/1178 -> ../a/adm1178`.
    """
    root = os.path.abspath(folder)
    inside = lambda path: os.path.commonpath([root, os.path.normpath(path)]) == root
    with tarfile.open(archive) as tar:
        members = tar.getmembers()
        for m in members:
            place = os.path.join(root, m.name)
            ok = (m.isfile() or m.isdir() or m.issym() or m.islnk()) and not os.path.isabs(m.name) and inside(place)
            if ok and (m.issym() or m.islnk()):
                # A symbolic link counts from its own folder, a hard link from the top.
                start = os.path.dirname(place) if m.issym() else root
                ok = not os.path.isabs(m.linkname) and inside(os.path.join(start, m.linkname))
            if not ok:
                fail(f"{Path(archive).name} holds {m.name!r}, which would land outside {folder}. Nothing was unpacked.")
        tar.extractall(folder, members, **({"filter": "fully_trusted"} if hasattr(tarfile, "fully_trusted_filter") else {}))


def size_text(n):
    return f"{n / 1e9:.2f} GB" if n >= 1e8 else f"{n / 1e6:.0f} MB" if n >= 1e6 else f"{max(n, 1000) / 1e3:.0f} kB"


def id_of(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


_digests = {}


def sha256(path):
    """A file's SHA-256, read once per run even if it has two names (the linked weights)."""
    info = os.stat(path)
    key = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns)
    if key not in _digests:
        digest = hashlib.sha256()
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(BLOCK), b""):
                digest.update(block)
        _digests[key] = digest.hexdigest()
    return _digests[key]


def is_file(path, digest):
    return path.is_file() and sha256(path) == digest


# The system --------------------------------------------------------------------

def this_platform():
    """The lock's name for this system, or None."""
    system, machine = platform.system(), platform.machine().lower()
    if system == "Darwin":
        if machine != "arm64":  # a python3 running under Rosetta says x86_64
            asked = subprocess.run(["/usr/sbin/sysctl", "-n", "hw.optional.arm64"], capture_output=True, text=True)
            machine = "arm64" if asked.stdout.strip() == "1" else machine
        return "macos-arm64" if machine == "arm64" else None
    if system == "Linux":
        return {"x86_64": "linux-x86_64", "amd64": "linux-x86_64", "aarch64": "linux-arm64", "arm64": "linux-arm64"}.get(machine)
    return None


def supported_platform(lock):
    name = this_platform()
    if name not in lock["python"]:
        fail(f"no singer for {platform.system()} on {platform.machine()}; it runs on Apple Silicon Macs, "
             "and on Linux on x86_64 and arm64")
    if name == "macos-arm64":
        version = platform.mac_ver()[0]
        if not version or int(version.split(".")[0]) < 14:
            fail(f"the singer needs macOS 14 or later; this Mac reports {version or 'an unknown version'}")
    if name.startswith("linux"):
        libc, version = platform.libc_ver()
        if libc != "glibc" or tuple(int(x) for x in version.split(".")[:2]) < (2, 28):
            fail(f"the singer needs a Linux with glibc 2.28 or later; this one has {libc or 'another C library'} {version}".rstrip())
    return name


# Downloads ---------------------------------------------------------------------

CUT_OFF = "it is damaged or incomplete"


def code_files(path, code):
    """The files we use from the code archive, by name. Raises if the archive can't be read to its end."""
    prefix, contents = code["prefix"], {}
    with tarfile.open(path) as tar:
        for member in tar:
            name = member.name[len(prefix):] if member.name.startswith(prefix) else None
            if member.isfile() and name in code["files"]:
                contents[name] = tar.extractfile(member).read()
    return contents


def problem_with(item, path):
    """Why a complete-looking download can't be used, or "".

    GitHub may rebuild the code archive with other bytes, so that one is judged by the
    files inside it, which the lock lists, and every other file by its own SHA-256.
    """
    if "files" not in item:
        return "" if sha256(path) == item["sha256"] else "its SHA-256 is not the one in the lock"
    try:
        contents = code_files(path, item)
    except (OSError, EOFError, tarfile.TarError, zlib.error):
        return CUT_OFF
    for name, digest in item["files"].items():
        if hashlib.sha256(contents.get(name, b"")).hexdigest() != digest:
            return f"{name} in it is missing or not the expected version"
    return ""


def tls():
    """Python's own certificates, or macOS's where this Python was installed without any."""
    context = ssl.create_default_context()
    if sys.platform == "darwin" and not context.get_ca_certs() and os.path.exists("/etc/ssl/cert.pem"):
        context.load_verify_locations("/etc/ssl/cert.pem")
    return context


class Progress:
    """One line for all downloads: rewritten in a terminal, else printed every tenth."""

    def __init__(self, total):
        self.total, self.done, self.shown = max(total, 1), 0, -1
        self.lock, self.live = threading.Lock(), sys.stdout.isatty()

    def add(self, n):
        with self.lock:
            self.done += n
            percent = min(100, 100 * self.done // self.total)
            step = percent if self.live else percent // 10 * 10
            if step > self.shown:
                self.shown = step
                text = f"  {step:3d}% of {size_text(self.total)}"
                print("\r" + text if self.live else text, end="" if self.live else "\n", flush=True)

    def end(self):
        if self.live:
            print(flush=True)


def part_of(path):
    return path.with_name(path.name + ".part")


def download(item, path, progress, stop, context):
    """Fetch one file, continuing a partial one, and accept it only if problem_with finds none.
    The size of the code archive may change (see there), so that one always starts over."""
    exact = "files" not in item
    part, problem = part_of(path), ""
    for attempt in range(6):
        if attempt:
            stop.wait(PAUSE * attempt)
        if stop.is_set():
            return
        have = part.stat().st_size if part.exists() else 0
        if have and (not exact or have > item["size"]):
            part.unlink()
            have = 0
        resumed = have > 0
        try:
            if not exact or have < item["size"]:
                headers = {"User-Agent": "neomusic-singer-fetch"}
                if have:
                    headers["Range"] = f"bytes={have}-"
                request = urllib.request.Request(item["url"], headers=headers)
                with urllib.request.urlopen(request, timeout=60, context=context) as response:
                    continues = str(response.headers.get("Content-Range", "")).startswith(f"bytes {have}-")
                    if have and not continues:  # the server sent the whole file again
                        progress.add(-have)
                        have = 0
                    with open(part, "ab" if have else "wb") as out:
                        while not stop.is_set():
                            block = response.read(BLOCK)
                            if not block:
                                break
                            out.write(block)
                            have += len(block)
                            progress.add(len(block))
                            if exact and have > item["size"]:
                                break
                if stop.is_set():
                    return
                if exact and have < item["size"]:
                    problem = f"the connection closed after {size_text(have)} of {size_text(item['size'])}"
                    continue
        except urllib.error.HTTPError as error:
            problem = f"the server answered {error.code} {error.reason}"
            error.close()
            if error.code == 416:
                part.unlink()
                progress.add(-have)
            elif error.code < 500 and error.code not in (408, 429):
                break
            continue
        except (OSError, EOFError, urllib.error.ContentTooShortError) as error:
            problem = str(getattr(error, "reason", error))
            continue
        except Exception as error:  # http.client's own errors, such as IncompleteRead
            problem = f"{type(error).__name__}: {error}"
            continue
        problem = problem_with(item, part)
        if not problem:
            os.replace(part, path)
            return
        part.unlink()
        progress.add(-have)
        if not resumed and problem != CUT_OFF:  # a fresh, complete copy is wrong too: trying again won't help
            break
    fail(f"could not download {item['url']}: {problem}. Run the command again to continue.")


def obtain(items, archives, own, offline):
    """Make sure every item is in the archive folder, whole. `own`: the folder is ours to repair."""
    missing = []
    for item in items:
        path = archives / item["file"]
        if path.exists():
            problem = problem_with(item, path)
            if not problem:
                continue
            if not own:
                fail(f"{path} is not the file the singer needs ({problem}); move it away and run this again")
            print(f"  {path.name} is damaged; downloading it again", flush=True)
            path.unlink()
        missing.append(item)
    if not missing:
        return
    if offline:
        fail(f"--offline, but these are not in {archives}:\n  " + "\n  ".join(i["file"] for i in missing))
    partial = {i["file"]: part_of(archives / i["file"]) for i in missing}
    held = sum(min(p.stat().st_size, i["size"]) for i in missing for p in [partial[i["file"]]] if "files" not in i and p.exists())
    progress, stop, context = Progress(sum(i["size"] for i in missing)), threading.Event(), tls()
    if held:
        print(f"  continuing after {size_text(held)}", flush=True)
        progress.add(held)
    pool = ThreadPoolExecutor(6)
    try:
        # As they finish: a small file's error must not wait for the weights.
        for result in as_completed([pool.submit(download, i, archives / i["file"], progress, stop, context) for i in missing]):
            result.result()
    finally:
        stop.set()  # after an error or Ctrl-C, the other downloads stop at their next block
        pool.shutdown()
        progress.end()


# The parts -------------------------------------------------------------------------

def tree(root):
    """Every file under root with its SHA-256, and every link with its target.
    Compiled Python is left out: running the singer may rewrite it."""
    files, found = [], {}
    for folder, folders, names in os.walk(root):
        folders[:] = [d for d in folders if d != "__pycache__"]
        for name in names + [d for d in folders if os.path.islink(os.path.join(folder, d))]:
            path = os.path.join(folder, name)
            if os.path.islink(path):
                found[os.path.relpath(path, root)] = "-> " + os.readlink(path)
            else:
                files.append(path)
    with ThreadPoolExecutor(4) as pool:
        for path, digest in zip(files, pool.map(sha256, files)):
            found[os.path.relpath(path, root)] = digest
    return found


def read_json(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def write_json(path, value):
    path.with_name(path.name + ".tmp").write_text(json.dumps(value), encoding="utf-8")
    os.replace(path.with_name(path.name + ".tmp"), path)


def run(command, what):
    """Run a step of the installation away from the user's own Python and pip settings."""
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("PYTHON", "PIP_")) and k not in ("VIRTUAL_ENV", "__PYVENV_LAUNCHER__", "NLTK_DATA")}
    with tempfile.TemporaryDirectory() as scratch:
        env.update(PIP_CONFIG_FILE=os.devnull, HF_HOME=scratch)
        done = subprocess.run([str(c) for c in command], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    if done.returncode:
        tail = "\n".join((done.stdout + done.stderr).strip().splitlines()[-15:])
        fail(f"{what} failed (exit {done.returncode}):\n{tail}")
    return done.stdout


class Singer:
    def __init__(self, lock, system, home, archives):
        self.home, self.archives = home, archives
        self.python = lock["python"][system]
        self.packages = [p for p in lock["packages"] if system in p["platforms"]]
        self.data, self.code, self.model, self.demo = lock["language_data"], lock["code"], lock["model"], lock["demo_voice"]
        pins = [i["sha256"] for i in [self.python, *self.packages, *self.data]]
        self.env = home / ("env-" + id_of(pins)[:12])
        self.env_prefix = self.env.name + "-"
        active_env = (home / "venv").resolve().parent
        if active_env.parent == home.resolve() and active_env.name.startswith(self.env_prefix):
            self.env = home / active_env.name
        self.repo = home / "SoulX-Singer"
        self.weights = self.repo / "pretrained_models" / "SoulX-Singer" / "model.pt"
        self.voice = home / "voices" / "english-demo"

    @property
    def venv_python(self):
        return self.env / "venv" / "bin" / "python"

    # Each part: is it there and whole?

    def env_ok(self):
        # The environment links to its Python by full path. If the singer's folder was moved
        # or copied, that link is dead or leads to the old place, though no file has changed.
        if not os.access(self.venv_python, os.X_OK) or self.env.resolve() not in self.venv_python.resolve().parents:
            return False
        listed = read_json(self.env / "files.json")
        if listed is None:
            return False
        found = tree(self.env)
        found.pop("files.json", None)
        return found == listed

    def code_ok(self):
        return all(is_file(self.repo / name, digest) for name, digest in self.code["files"].items())

    def weights_ok(self):
        return is_file(self.weights, self.model["sha256"])

    def voice_id(self):
        return id_of([self.demo, self.code["files"][self.demo["source"]], sha256(DEMO_SCORE)])

    def voice_ok(self):
        made = read_json(self.voice / ".made.json") or {}
        return (made.get("id") == self.voice_id() and is_file(self.voice / "voice.wav", made.get("wav"))
                and is_file(self.voice / "voice.neomusic", sha256(DEMO_SCORE)))

    # Each part: make it from the downloaded files.

    def build_env(self):
        """A complete environment, or none: files.json is written last, once it works."""
        unpack(self.archives / self.python["file"], self.env)
        run([self.env / "python" / "bin" / "python3", "-I", "-m", "venv", self.env / "venv"], "making the Python environment")
        pip = [self.venv_python, "-I", "-m", "pip", "install", "--no-index", "--no-deps", "--no-build-isolation",
               "--no-cache-dir", "--disable-pip-version-check", "--quiet"]
        # setuptools first: two packages come as source and are built with it.
        for first in (True, False):
            files = [self.archives / p["file"] for p in self.packages if (p["name"] == "setuptools") == first]
            if files:
                run([*pip, *files], "installing the Python packages")
        for item in self.data:
            folder = self.env / "venv" / "nltk_data" / item["folder"]  # NLTK looks here by itself
            folder.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(self.archives / item["file"], folder / item["file"])
            with zipfile.ZipFile(folder / item["file"]) as z:
                z.extractall(folder)
        sounds = run([self.venv_python, "-I", "-c", WORD_TEST, self.repo], "testing the new environment").strip()
        if sounds.splitlines()[-1:] != [WORD_SOUNDS]:
            fail(f"testing the new environment failed: 'lights' became {sounds!r}, not {WORD_SOUNDS!r}")
        write_json(self.env / "files.json", tree(self.env))

    def unpack_code(self):
        contents = code_files(self.archives / self.code["file"], self.code)  # obtain has checked them
        for name, data in contents.items():
            (self.repo / name).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / name).write_bytes(data)

    def place_weights(self):
        """A second name for the downloaded file where the disk allows it, else a copy."""
        self.weights.parent.mkdir(parents=True, exist_ok=True)
        fresh = part_of(self.weights)
        if fresh.exists():
            fresh.unlink()
        try:
            os.link(self.archives / self.model["file"], fresh)
        except OSError:
            shutil.copyfile(self.archives / self.model["file"], fresh)
        os.replace(fresh, self.weights)

    def make_voice(self):
        self.voice.mkdir(parents=True, exist_ok=True)
        fresh, demo = self.voice / ".new.wav", self.demo
        run([self.venv_python, "-I", "-c", CUT_VOICE, self.repo / demo["source"], demo["start"], demo["seconds"],
             demo["rate"], fresh], "cutting the demo voice")
        os.replace(fresh, self.voice / "voice.wav")
        shutil.copyfile(DEMO_SCORE, self.voice / "voice.neomusic")
        write_json(self.voice / ".made.json", {"id": self.voice_id(), "wav": sha256(self.voice / "voice.wav")})


def existing(path):
    while not path.exists():
        path = path.parent
    return path


def check_space(singer, items, building, linking):
    """Stop before downloading if the disk can't hold it all."""
    need = {}

    def add(path, n):
        place = existing(path)
        volume = os.stat(place).st_dev
        need[volume] = (place, need.get(volume, (place, 0))[1] + n)

    for item in items:
        path = singer.archives / item["file"]
        if not path.exists():
            part = part_of(path)
            add(singer.archives, item["size"] - (min(part.stat().st_size, item["size"]) if part.exists() else 0))
    if building:  # unpacked, the packages take about four times their download
        add(singer.home, 4 * sum(p["size"] for p in [singer.python, *singer.packages]))
    if linking and os.stat(existing(singer.archives)).st_dev != os.stat(existing(singer.home)).st_dev:
        add(singer.home, singer.model["size"])
    for place, n in need.values():
        free = shutil.disk_usage(place).free
        if free < n:
            fail(f"not enough space: {size_text(n)} needed on the disk of {place}, {size_text(free)} free")


def claim(home):
    """Mark the folder as ours, refusing one that isn't. Returns the open marker, locked."""
    marker = home / MARKER
    if home.exists() and not marker.exists() and (not home.is_dir() or any(home.iterdir())):
        by_hand = home / "SoulX-Singer" / "pretrained_models" / "SoulX-Singer"
        if by_hand.is_dir():
            fail(f"{home} holds a singer that was set up by hand. It goes on working as it is, on the CPU if its PyTorch "
                 "is old. To replace it, move the folder away, then reuse its weights with:\n"
                 "  neomusic singer fetch --archive-dir MOVED/SoulX-Singer/pretrained_models/SoulX-Singer")
        fail(f"refusing non-empty folder {home} without {MARKER}; point NEOMUSIC_SINGER_HOME at an empty one")
    home.mkdir(parents=True, exist_ok=True)
    held = open(marker, "a")
    try:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        held.close()
        fail(f"another 'neomusic singer fetch' is working in {home}")
    if held.tell() == 0:
        held.write("Created by 'neomusic singer fetch'. 'neomusic singer clean' removes this directory.\n")
        held.flush()
    return held


def install(lock, home, archive_dir, offline):
    system = supported_platform(lock)
    archives = archive_dir or home / "downloads"
    with claim(home):
        if (home / ".singer-current").is_symlink():
            route_public_paths(home)
        install_parts(Singer(lock, system, home, archives), lock, system, archive_dir is None, offline)


# Public paths used by the renderer. Each follows the same release pointer.
PUBLIC_PARTS = ("SoulX-Singer", "venv", "voices/english-demo")


def route_public_paths(home):
    """Move a pre-release-layout install behind the pointer, keeping its contents.
    Each rename is recoverable if fetch is interrupted during this one-time migration."""
    current = home / ".singer-current"
    legacy = home / ".singer-legacy"
    if not current.is_symlink():
        legacy.mkdir(exist_ok=True)
        current.symlink_to(legacy.name)
    for name in PUBLIC_PARTS:
        public = home / name
        target = os.path.relpath(current / name, public.parent)
        if public.is_symlink() and os.readlink(public) == target:
            continue
        public.parent.mkdir(parents=True, exist_ok=True)
        if public.exists() or public.is_symlink():
            saved = legacy / name
            saved.parent.mkdir(parents=True, exist_ok=True)
            if public.is_symlink():  # the old venv link is relative to home
                if not saved.is_symlink():
                    saved.symlink_to(os.path.relpath(public.resolve(), saved.parent))
                public.unlink()
            else:
                public.rename(saved)
        public.symlink_to(target)


def stage_install(active, env, code, weights, voice):
    home = active.home
    release = Path(tempfile.mkdtemp(prefix=".singer-release-", dir=home))
    staged = copy.copy(active)
    staged.repo = release / "SoulX-Singer"
    staged.weights = staged.repo / active.weights.relative_to(active.repo)
    staged.voice = release / "voices" / "english-demo"
    current = home / ".singer-current"
    try:
        if code:
            for name in active.code["files"]:
                target = staged.repo / name
                target.parent.mkdir(parents=True, exist_ok=True)
                os.link(active.repo / name, target)
        else:
            print("Unpacking the model's code", flush=True)
            staged.unpack_code()
        if weights:
            staged.weights.parent.mkdir(parents=True, exist_ok=True)
            os.link(active.weights, staged.weights)
        else:
            staged.place_weights()
        if not env:
            print("Building the Python environment (offline; about a minute)", flush=True)
            staged.env = Path(tempfile.mkdtemp(prefix=active.env_prefix, dir=home))
            staged.build_env()
        elif not code:
            sounds = run([staged.venv_python, "-I", "-c", WORD_TEST, staged.repo], "testing the updated code")
            if sounds.strip().splitlines()[-1:] != [WORD_SOUNDS]:
                fail("testing the updated code failed")
        (release / "venv").symlink_to(os.path.relpath(staged.env / "venv", release))
        if voice:
            shutil.copytree(active.voice, staged.voice)
        else:
            print("Cutting the English demo voice", flush=True)
            staged.make_voice()
        route_public_paths(home)
        fresh = home / ".singer-next"
        fresh.unlink(missing_ok=True)
        fresh.symlink_to(release.name)
        os.replace(fresh, current)
    finally:
        if current.resolve() != release.resolve():
            shutil.rmtree(release)
            if staged.env != active.env:
                shutil.rmtree(staged.env)
    for old in [home / ".singer-legacy", *home.glob(".singer-release-*"), *home.glob("env-*")]:
        if old.is_dir() and old not in (release, staged.env):
            shutil.rmtree(old)


def install_parts(singer, lock, system, own, offline):
    """The work of install, in a folder that is ours. `own`: so is the archive folder."""
    home, archives = singer.home, singer.archives
    print(f"NeoMusic's singer (SoulX-Singer) for {system}, in {home}", flush=True)

    env, code, weights, voice = singer.env_ok(), singer.code_ok(), singer.weights_ok(), singer.voice_ok()
    parts = [("the model's weights", [] if weights else [singer.model]),
             (f"PyTorch and {len(singer.packages) - 1} other Python packages", [] if env else singer.packages),
             ("Python " + lock["python_version"], [] if env else [singer.python]),
             ("SoulX-Singer's code", [] if code else [singer.code]),
             ("language data for English", [] if env else singer.data)]
    items = [i for _, needed in parts for i in needed]
    absent = [(name, sum(i["size"] for i in needed if not (archives / i["file"]).exists())) for name, needed in parts]
    total = sum(n for _, n in absent)
    if total and not offline:
        print("To download:")
        for name, n in absent:
            if n:
                print(f"  {name:42s} {size_text(n):>8s}")
        print(f"  {'total':42s} {size_text(total):>8s}   into {archives}", flush=True)
    check_space(singer, items, not env, not weights)
    if items:
        archives.mkdir(parents=True, exist_ok=True)
        obtain(items, archives, own, offline)

    ready = env and code and weights and voice and (home / "venv").resolve() == (singer.env / "venv").resolve()
    if not ready:
        stage_install(singer, env, code, weights, voice)
    if own and archives.is_dir():  # leftovers of versions no longer used
        keep = {i["file"] for i in [singer.model, singer.code, singer.python, *singer.packages, *singer.data]}
        for old in archives.iterdir():
            if old.is_file() and old.name not in keep:
                old.unlink()
    if ready:
        print("Already installed; every file is as it should be.")
    print(f"The singer is ready. Try:\n  neomusic render '{EXAMPLE}' -o harbour-lights.wav", flush=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--home", type=Path, required=True, help="the singer's folder")
    parser.add_argument("--archive-dir", type=Path, help="keep downloads here instead of HOME/downloads")
    parser.add_argument("--offline", action="store_true", help="use only files already downloaded")
    args = parser.parse_args(argv)
    lock = json.loads(LOCK.read_text(encoding="utf-8"))
    absolute = lambda path: Path(os.path.abspath(path.expanduser()))
    try:
        install(lock, absolute(args.home), args.archive_dir and absolute(args.archive_dir), args.offline)
    except KeyboardInterrupt:
        fail("stopped. Run the command again to continue.")


if __name__ == "__main__":
    main()
