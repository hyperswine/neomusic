#!/usr/bin/env python3
"""Write scripts/singer.lock.json: every file `neomusic singer fetch` installs.

    python3 scripts/lock-singer.py          # needs uv, Python 3.11+ and the network

For maintainers, when the singer should move to newer versions. Users never run it:
scripts/fetch-singer.py installs exactly the files the lock lists, so a new upstream
release changes nothing until this script is run and its result is committed.
To move versions, edit the pins below, run this, then sing the example scores.
"""
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import urllib.parse
import urllib.request
from pathlib import Path

LOCK = Path(__file__).resolve().with_name("singer.lock.json")

# What the runner and SoulX-Singer's singing path import, not its preprocessing.
# pyworld-prebuilt is pyworld with ready-built wheels; pyworld itself needs a C++
# compiler. tokenizers 0.19 (through transformers 4.41) and numpy 1.26 have nothing
# ready-built after Python 3.12, and torch 2.16 needs at least 3.11.
PYTHON = "3.12"
REQUIREMENTS = """\
torch==2.16.0
torchaudio==2.11.1
transformers==4.41.2
accelerate==1.11.0
omegaconf==2.3.0
librosa==0.11.0
scipy==1.15.3
numpy==1.26.4
soundfile==0.13.1
tqdm==4.67.1
g2p_en==2.1.0
nltk==3.9.2
pyworld-prebuilt==0.3.5.post2
setuptools<81
"""
# Packages published only as source. Both are plain Python, so no compiler is needed.
SOURCE_ONLY = {"distance", "antlr4-python3-runtime"}

# The systems NeoMusic is released for: uv's name, how wheels name it, and Python's build.
PLATFORMS = {
    "macos-arm64": ("aarch64-apple-darwin", r"macosx_\d+_\d+_(arm64|universal2)", "aarch64-apple-darwin"),
    "linux-x86_64": ("x86_64-manylinux_2_28", r"manylinux\w*_x86_64", "x86_64-unknown-linux-gnu"),
    "linux-arm64": ("aarch64-manylinux_2_28", r"manylinux\w*_aarch64", "aarch64-unknown-linux-gnu"),
}
PYTHON_RELEASE, PYTHON_VERSION = "20261215", "3.12.16"
PYTHON_BUILDS = "https://github.com/astral-sh/python-build-standalone/releases/download"

MODEL = {
    "file": "model.pt",
    "url": "https://huggingface.co/Soul-AILab/SoulX-Singer/resolve/40493ad90286056c7a9095035164434a79daa8c9/model.pt",
    "size": 2818092278,
    "sha256": "447eaf41f91a6b6659d55e9ec3c9b809221724fb8592aebaec35a23751a5b500",
}
CODE_COMMIT = "81aeb3ae772c70093c3de74dc23c92d983801ae4"
CODE_URL = f"https://codeload.github.com/Soul-AILab/SoulX-Singer/tar.gz/{CODE_COMMIT}"
CODE_FILES = re.compile(r"LICENSE|cli/inference\.py|soulxsinger/.+|example/audio/en_prompt\.mp3")

# g2p_en would download these itself, into the home folder and under an old name.
NLTK_COMMIT = "550b6625bcef1f2abff2ff770a5a0d272c9c6b2a"
NLTK_FILES = ["taggers/averaged_perceptron_tagger_eng", "taggers/averaged_perceptron_tagger", "corpora/cmudict"]


def get(url):
    with urllib.request.urlopen(url, timeout=120) as response:
        return response.read()


def described(url, data, **more):
    return {"file": file_name(url), "url": url, "size": len(data), "sha256": hashlib.sha256(data).hexdigest(), **more}


def file_name(url):
    return urllib.parse.unquote(url.rsplit("/", 1)[1])


def size_of(url):
    with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60) as response:
        return int(response.headers["Content-Length"])


def resolve(platform, tmp):
    """The one file to install for each package on a platform."""
    uv_name, tag, _ = PLATFORMS[platform]
    source, out = tmp / "requirements.in", tmp / f"pylock.{platform}.toml"
    source.write_text(REQUIREMENTS)
    command = ["uv", "pip", "compile", str(source), "--python-version", PYTHON, "--python-platform", uv_name,
               "--format", "pylock.toml", "-o", str(out), "--quiet", "--no-config"]
    if platform.startswith("linux"):
        command += ["--torch-backend", "cpu"]  # the NVIDIA packages are gigabytes, and untested here
    env = {"PATH": os.environ["PATH"], "HOME": str(Path.home()), "MACOSX_DEPLOYMENT_TARGET": "14.0"}
    subprocess.run(command, check=True, env=env)
    files = []
    for package in tomllib.loads(out.read_text())["packages"]:
        name = package["name"]
        wheels = package.get("wheels", [])
        built = [w for w in wheels if re.search(tag, file_name(w["url"]))]
        plain = [w for w in wheels if file_name(w["url"]).endswith("-none-any.whl")]
        if built or plain:
            # One made for this system alone, before one that also carries Intel code.
            chosen = min(built or plain, key=lambda w: "universal2" in w["url"])
        elif name in SOURCE_ONLY:
            chosen = package["sdist"]
        else:
            sys.exit(f"lock-singer: {name} {package['version']} has no wheel for {platform}")
        files.append({"name": name, "version": package["version"], "file": file_name(chosen["url"]), "url": chosen["url"],
                      "size": chosen.get("size") or size_of(chosen["url"]), "sha256": chosen["hashes"]["sha256"]})
    return files


def main():
    sums = get(f"{PYTHON_BUILDS}/{PYTHON_RELEASE}/SHA256SUMS").decode()
    pythons, packages = {}, {}
    with tempfile.TemporaryDirectory() as tmp:
        for platform, (_, _, build) in PLATFORMS.items():
            name = f"cpython-{PYTHON_VERSION}+{PYTHON_RELEASE}-{build}-install_only_stripped.tar.gz"
            url = f"{PYTHON_BUILDS}/{PYTHON_RELEASE}/{urllib.parse.quote(name)}"
            digest = re.search(rf"^([0-9a-f]{{64}})\s+{re.escape(name)}$", sums, re.M).group(1)
            pythons[platform] = {"file": name, "url": url, "size": size_of(url), "sha256": digest}
            # A file several systems share is listed once.
            for item in resolve(platform, Path(tmp)):
                packages.setdefault(item["file"], {**item, "platforms": []})["platforms"].append(platform)

    archive = get(CODE_URL)
    files = {}
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        for member in tar:
            name = member.name.partition("/")[2]
            if member.isfile() and CODE_FILES.fullmatch(name):
                files[name] = hashlib.sha256(tar.extractfile(member).read()).hexdigest()
    code = {**described(CODE_URL, archive), "file": f"SoulX-Singer-{CODE_COMMIT[:7]}.tar.gz",
            "prefix": f"SoulX-Singer-{CODE_COMMIT}/", "files": dict(sorted(files.items()))}

    data = []
    for path in NLTK_FILES:
        url = f"https://raw.githubusercontent.com/nltk/nltk_data/{NLTK_COMMIT}/packages/{path}.zip"
        data.append(described(url, get(url), folder=path.split("/")[0]))

    lock = {
        "note": "Written by scripts/lock-singer.py; edit the pins there, not here.",
        "python_version": PYTHON,
        "model": MODEL,
        "code": code,
        "python": pythons,
        "packages": sorted(packages.values(), key=lambda p: (p["name"], p["file"])),
        "language_data": data,
        # The bundled English recording is 10.8 s, but its score covers only this passage.
        "demo_voice": {"source": "example/audio/en_prompt.mp3", "start": 5.22, "seconds": 5.06, "rate": 24000},
    }
    LOCK.write_text(json.dumps(lock, indent=1) + "\n")
    for platform in PLATFORMS:
        mine = [p for p in lock["packages"] if platform in p["platforms"]]
        total = sum(p["size"] for p in [MODEL, code, pythons[platform], *mine, *data])
        print(f"{platform}: {len(mine)} packages, {sum(p['size'] for p in mine) / 1e6:.0f} MB; everything {total / 1e9:.2f} GB")


if __name__ == "__main__":
    main()
