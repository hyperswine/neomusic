# Installing the singer

Kind: intent and record. Issue: #42. Written against main at 3ad8e0e,
after 1.0.3.0; implemented in the same change, for 1.0.4.0, on top of 1.0.3.1.

[VOICE-LINES](2026-12-20-VOICE-LINES.md) planned the singer's setup as its own command,
kept apart from `samples fetch`, and the CPU as the default until the GPU path works.
This page is that command, and the GPU test that decides which PyTorch it installs.

## Problem

A score can sing since 1.0.3.0, but only where SoulX-Singer was set up by hand, and no
page explains how. A new user who renders `harbour-lights.neomusic` meets one error after
another (a missing `voice.wav`, then four missing singer files, later missing language
data), and none of them says what to run.

## The Apple GPU works

Tested on 23 December 2026 on an M4 Mac mini (16 GB) with phrases of `harbour-lights` and
of a 15-phrase song, 5 to 8 seconds each.

Seconds of work for each second of singing:

| setup | quiet Mac | Mac busy with other work |
|---|---|---|
| today: CPU, PyTorch 2.2.0 | 3.7 and 4.2 (2 phrases) | 4.6 to 7.9 (7 phrases) |
| CPU, PyTorch 2.16.0 | 3.3 (1 phrase) | 7.6 and 8.6 (2 phrases) |
| **GPU, PyTorch 2.16.0** | **1.7 and 1.8 (2 phrases)** | **1.8 to 2.2 (12 takes)** |

The same 8 phrases, sung by today's setup and on the GPU:

| | today | GPU |
|---|---|---|
| notes within 50 cents of the written pitch, of 71 | 68 | 68 |
| median pitch error | 7 cents | 7 cents |
| words Whisper misheard, of 57 | 8 | 8 |

- **Speed.** The GPU is 2.2 to 2.4 times as fast as today's setup on a quiet Mac, and more
  on a busy one, because it hardly uses the CPU. At that rate a song with 83 seconds of
  singing takes about 2.5 minutes instead of 5 to 6, loading the model included.
- **Same take.** With the same PyTorch and the same starting noise, the CPU and the GPU
  sing the same audio: the difference is at least 70 dB below the voice (2 phrases). The
  GPU also repeats itself exactly (3 phrases, sung from two separate installs).
- **A new PyTorch changes a take slightly.** Between 2.2.0 and 2.16.0 the sound differs by
  1.1 dB (log-mel level, 8 phrases). Two ordinary takes of a phrase differ by about 9 dB.
- **Memory.** 3.1 GB on the GPU, and 4.1 GB for a 27-second phrase, which sang almost as fast
  (1.9).
- **Half precision** gained only 4%, so it isn't used.

So the setup installs PyTorch 2.16.0, and the singer uses the GPU where there is one.

## The command

```sh
neomusic singer fetch [--archive-dir DIR] [--offline]
neomusic singer path
neomusic singer clean [--yes]
```

The words, options and rules are those of `samples`. Everything lives in one folder,
`NEOMUSIC_SINGER_HOME` or else `~/.local/share/soulx-singer`, where the runner already
looks. `clean` only removes a folder that `fetch` made, and `fetch` refuses a non-empty
folder it did not make. A setup made by hand is such a folder: it goes on working as it
is, or you move it aside and `--archive-dir` reuses its weights.

`fetch` first prints what is missing, its size, and where it goes. On a Mac:

| part | download |
|---|---|
| the model's weights | 2.82 GB |
| PyTorch and 57 other Python packages | 0.26 GB |
| Python 3.12 | 23 MB |
| SoulX-Singer's code | 13 MB |
| language data for English | 5 MB |
| **total** | **3.1 GB**, about 4.2 GB on disk |

On Linux the total is 3.2 or 3.3 GB.

It stops before downloading if the disk is too full or the system isn't supported. Then
it downloads, checks every file's SHA-256, builds the Python environment without using
the network, cuts the demo voice, and has the new environment turn one word into sounds
to show that it works. Running it again checks every file and repairs what is missing or
damaged. An interrupted download continues where it stopped. When a later NeoMusic moves
to newer versions, `fetch` builds the new environment beside the old one and switches when
it works.

It needs only `python3`, as `samples fetch` does: no `ffmpeg`, compiler, `git` or `uv`.

Tried on 23 December, each time from an empty home folder:

- **This Mac, with its own Python 3.9.** `singer fetch`, then `render` of
  `harbour-lights.neomusic`, which took 37 seconds. A second install sang exactly the
  same audio. PyTorch's download was continued from a partial file. The weights were a
  copy of the ones already here, so their 2.8 GB download itself was not repeated.
- **Linux on arm64** (Debian 12 in a virtual machine with 4 cores and 6 GB of memory).
  `singer fetch` worked, and the runner sang the first line on the CPU in 94 seconds.
- **Linux on x86_64** has not been tried. Its files are pinned the same way.

An install from Hackage has no `scripts/` folder, so it can neither fetch the singer nor
sing. Both messages say so and name Homebrew, a release archive or a checkout.

## Choices

- **Its own Python.** PyTorch 2.16 needs Python 3.11 or later, and two packages the
  singer needs have nothing ready-built after 3.12. A user's `python3` is often newer, so
  `fetch` downloads a pinned Python 3.12 (python-build-standalone, the one `uv` uses).
- **One lock file, `scripts/singer.lock.json`,** lists every file for each system with
  its address, size and SHA-256. The installer resolves nothing, so an upstream release
  can't change what users get. `scripts/lock-singer.py` rewrites it when we choose to
  move versions.
- **`pyworld` from `pyworld-prebuilt`,** a ready-built copy by another publisher. The
  original would need a C++ compiler on the user's machine. Both give the same pitch
  curve for the demo voice to the four decimals the cache key uses.
- **Language data in the singer's folder.** `g2p_en` downloads it to `~/nltk_data` under
  an old name, and the first render on a clean machine then stops. `fetch` supplies the
  right files.
- **CPU packages on Linux.** The packages for NVIDIA cards are 3.3 GB instead of 0.4 GB, and
  nobody has tested them here.

## What changes in `render`

- **Messages.** When the demo voice or the singer is missing, the error says
  `run: neomusic singer fetch`.
- **The demo voice.** `fetch` makes `voices/english-demo` in the singer's folder, not
  beside the example, because a Homebrew upgrade would delete it there. A score's voice
  folder is looked up next to the score, then in the sample directories, then in the
  singer's folder, and a folder without a recording no longer hides a complete one. So
  `sung "voices/english-demo"` works from any score.
- **The device.** `NEOMUSIC_SINGER_DEVICE` defaults to `auto`: the Apple GPU if it can run
  the whole model, else the CPU. The runner tries the operation that older versions lack,
  so an existing setup with PyTorch 2.2 stays on the CPU.
- **One take on every device.** The runner draws the model's starting noise on the CPU and
  leaves the device out of the seed and the cache key. Lines sung before this change keep
  their takes.
- **Reading the voice.** PyTorch's audio loader now needs FFmpeg libraries, so the runner
  reads `voice.wav` with `soundfile`, which is already installed.
- **Less memory while loading.** SoulX-Singer's loader held the weights twice, and on the
  6 GB Linux machine it was killed. The runner now has PyTorch read them from disk as it
  copies them.

## Done when

- One command and one `render` on an empty home folder sing `harbour-lights.neomusic`.
- Tests cover it without the network or the model, using small stand-in files: a first
  run, a second run, a damaged file, an interrupted download, `--offline`, a folder that
  isn't ours, and each error message.
- REFERENCE, README, CHANGELOG, the demo voice's README and CI know the command. The
  version becomes 1.0.4.0.

## Not covered

NVIDIA cards, Intel Macs (NeoMusic has no release for them), and voices in other
languages.

## Alternatives

- **A written procedure.** About seven steps, and every reader meets the traps above
  again when a package changes.
- **`uv` with its own lock file.** Less code here, but users would have to install `uv`
  first.
- **Staying on PyTorch 2.2.** It works, but only on the CPU.
