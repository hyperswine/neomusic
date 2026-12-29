#!/usr/bin/env python3
"""External singing runner for NeoMusic voice lines (SoulX-Singer + phrase cache).

Reads a JSON request describing a reference voice and one or more phrases,
checks the content-addressed phrase cache first, and synthesizes only cache
misses, each seeded from a hash of what the score asks for.
Prints a JSON response to stdout with the cached WAV path for every phrase.
"""
import argparse
import hashlib
import json
import math
import os
import platform
import subprocess
import random
import shutil
import struct
import sys
import tempfile
import wave
from contextlib import contextmanager, redirect_stdout
from pathlib import Path

ENGINE_VERSION = "soulx-singer-v2"
SAMPLE_RATE = 24000
FRAME_RATE = 50.0  # 24000 Hz / 480-sample hop
INSTALL_HINT = "To install it, run: neomusic singer fetch"
# Seeds and cache keys name this device whichever one sings. The starting noise is drawn on
# the CPU, so every device sings the same take and a cached line is good on all of them.
KEY_DEVICE = "cpu"

# Fillers checked before CMUdict / g2p_en (g2p_en reads "mmm" as "mem").
FILLERS = {
    "mmm": ["M"],
    "mm": ["M"],
    "hmm": ["HH", "M"],
    "ooh": ["UW1"],
    "ahh": ["AA1"],
    "oh": ["OW1"],
}


def default_cache_dir() -> Path:
    env = os.environ.get("NEOMUSIC_VOICE_CACHE")
    if env:
        return Path(env)
    xdg = os.environ.get("XDG_CACHE_HOME")
    base = Path(xdg) if xdg else Path.home() / ".cache"
    return base / "neomusic" / "voice-cache"


def default_soulx_dir() -> Path:
    env = os.environ.get("NEOMUSIC_SINGER_HOME")
    if env:
        return Path(env)
    xdg = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg) if xdg else Path.home() / ".local" / "share"
    return base / "soulx-singer"


def file_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def weights_fingerprint(model_path: Path) -> str:
    """Fast content fingerprint for a multi-GB checkpoint: size + first/last 1 MiB."""
    size = model_path.stat().st_size
    h = hashlib.sha256()
    h.update(str(size).encode("ascii"))
    with model_path.open("rb") as f:
        head = f.read(1 << 20)
        h.update(head)
        if size > (1 << 20):
            f.seek(max(0, size - (1 << 20)))
            h.update(f.read(1 << 20))
    return f"size:{size}:sha256:{h.hexdigest()}"


def canonical_phrase(phrase: dict) -> dict:
    return {
        "language": phrase.get("language", "English"),
        "control": phrase.get("control", "score"),
        "notes": [
            {
                "kind": n["kind"],
                **({"phones": n["phones"]} if "phones" in n else {}),
                "word": n.get("word", ""),
                "hyphen": bool(n.get("hyphen", False)),
                "midi": int(n.get("midi", 0)),
                "duration": round(float(n["duration"]), 6),
            }
            for n in phrase["notes"]
        ],
        "f0": [round(float(x), 4) for x in phrase.get("f0", [])],
    }


def phrase_cache_key(
    engine_version: str,
    weights_fp: str,
    voice_wav_hash: str,
    voice_prompt: dict,
    phrase: dict,
    device: str,
    pitch_curves: list = None,
) -> str:
    """Hash everything that decides how a phrase sounds.

    Without `pitch_curves` this is what the score asks for, which seeds the phrase:
    changing how curves are shaped then keeps the same take, so two settings can be
    compared. Melody control also sings from the shaped curves of the phrase and of
    the reference voice, so its cache key covers both. Score control ignores them.
    """
    payload = {
        "engine_version": engine_version,
        "weights": weights_fp,
        "device": device,
        "voice_wav_sha256": voice_wav_hash,
        "voice_prompt": canonical_phrase(voice_prompt),
        "phrase": canonical_phrase(phrase),
    }
    if pitch_curves is not None:
        payload["pitch_curves"] = [[round(float(x), 4) for x in curve] for curve in pitch_curves]
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def seed_from_hash(hex_hash: str) -> int:
    return int(hex_hash[:8], 16) & 0x7FFFFFFF


def is_vowel(phone: str) -> bool:
    return bool(phone) and phone[-1] in ("0", "1", "2")


def split_syllable_phonemes(phones: list, count: int):
    """Split a word's ARPAbet phonemes across `count` hyphenated syllables.

    Each syllable receives one vowel, with consonants between vowels assigned
    to the later syllable. Returns None if there are fewer vowels than syllables.
    """
    if count <= 1:
        return [phones]
    vowel_indices = [i for i, p in enumerate(phones) if is_vowel(p)]
    if len(vowel_indices) < count:
        return None
    chunks = []
    start = 0
    for idx in range(count - 1):
        cut = vowel_indices[idx] + 1
        chunks.append(phones[start:cut])
        start = cut
    chunks.append(phones[start:])
    return chunks


def lookup_word_phonemes(g2p_fn, word: str) -> list:
    key = word.lower().strip()
    if key in FILLERS:
        return list(FILLERS[key])
    phones = [p for p in g2p_fn(word) if p.strip() and p[0].isalpha()]
    return phones if phones else ["AA1"]


def prompt_with_f0(prompt: dict) -> dict:
    """Support v1 requests whose reference only supplies MIDI notes."""
    if prompt.get("f0") or prompt.get("control", "score") != "score":
        return prompt
    frames = []
    end = 0.0
    for note in prompt["notes"]:
        end += float(note["duration"])
        hz = 0.0 if note["kind"] == "rest" else 440.0 * 2 ** ((int(note["midi"]) - 69) / 12)
        # A frame belongs to the note containing its 20 ms midpoint.
        frames.extend([hz] * (math.ceil(end * 50 - 0.5) - len(frames)))
    frames.extend([0.0] * (math.ceil(end * 50) - len(frames)))
    return {**prompt, "f0": frames}


def _hz_to_cents(hz: float) -> float:
    return 1200.0 * math.log2(hz / 440.0)


def _cents_to_hz(cents: float) -> float:
    return 440.0 * (2.0 ** (cents / 1200.0))


def _smooth_step(x: float) -> float:
    """Raised-cosine ease on [0, 1]."""
    x = max(0.0, min(1.0, x))
    return 0.5 - 0.5 * math.cos(math.pi * x)


def humanize_f0_contour(f0: list, seed: int = 0) -> list:
    """Turn rigid, flat 50 Hz MIDI-stepped F0 contours into smoother sung curves.

    Preserves every unvoiced frame (0.0) and the exact frame count while:
    - easing sharp pitch steps (>= 50 cents) across ~2-4 frames in log-frequency
      space so SoulX-Singer glides through its 20-cent bins instead of snapping,
    - adding a gentle onset scoop (~25 cents flat -> 0 over ~60 ms) after rests,
    - adding subtle delayed vibrato (5.1-5.5 Hz, up to +/-16-20 cents after 260 ms)
      only on flat sustained segments (std < 3 cents) so authored vibrato or
      bends stay untouched.
    """
    n = len(f0)
    if n < 2:
        return list(f0)
    vals = [float(x) for x in f0]
    cents = [_hz_to_cents(x) if x > 0.0 else None for x in vals]
    rng = random.Random(seed)
    out = list(cents)

    # 1. Partition into contiguous voiced runs.
    runs = []
    i = 0
    while i < n:
        if cents[i] is None:
            i += 1
            continue
        j = i
        while j < n and cents[j] is not None:
            j += 1
        runs.append((i, j))
        i = j

    for r_start, r_end in runs:
        # 2. Identify sharp note boundaries within the voiced run.
        boundaries = [r_start]
        for k in range(r_start + 1, r_end):
            if abs(cents[k] - cents[k - 1]) >= 50.0:
                boundaries.append(k)
        boundaries.append(r_end)

        # Gentle onset scoop after a rest on notes >= 0.24 s (12 frames).
        first_end = boundaries[1]
        if first_end - r_start >= 12:
            scoop_frames = min(4, max(3, (first_end - r_start) // 5))
            scoop_depth = 22.0 + 8.0 * rng.random()
            for d in range(scoop_frames):
                u = d / float(scoop_frames)
                out[r_start + d] -= scoop_depth * (1.0 - _smooth_step(u))

        # 3. Subtle delayed vibrato on flat sustained segments >= 0.56 s (28 frames).
        for b_idx in range(len(boundaries) - 1):
            s, e = boundaries[b_idx], boundaries[b_idx + 1]
            seg_len = e - s
            if seg_len < 28:
                continue
            body = cents[s + 2 : e - 1]
            if not body:
                continue
            mean_c = sum(body) / len(body)
            var_c = sum((c - mean_c) ** 2 for c in body) / len(body)
            if math.sqrt(var_c) >= 3.0:
                continue  # Already has authored bend or vibrato.
            delay_frames = 13  # 260 ms
            vib_rate_hz = 5.1 + 0.4 * rng.random()
            vib_depth_cents = 16.0 + 4.0 * rng.random()
            vib_phase = rng.uniform(0.0, 2.0 * math.pi)
            for k in range(s + delay_frames, e):
                t_sec = (k - (s + delay_frames)) / FRAME_RATE
                ramp = _smooth_step(min(1.0, t_sec / 0.22))
                out[k] += vib_depth_cents * ramp * math.sin(2.0 * math.pi * vib_rate_hz * t_sec + vib_phase)

        # 4. Smooth step/leap transitions across internal boundaries (raised-cosine blend).
        if len(boundaries) > 2:
            snapshot = list(out)
            for b_idx in range(1, len(boundaries) - 1):
                b = boundaries[b_idx]
                prev_seg_len = b - boundaries[b_idx - 1]
                next_seg_len = boundaries[b_idx + 1] - b
                jump = abs(cents[b] - cents[b - 1])
                half = 2 if jump >= 500.0 else 1
                left = min(half, max(0, prev_seg_len // 3))
                right = min(half + 1, max(0, next_seg_len // 3))
                if left == 0 and right == 0:
                    continue
                src_c = snapshot[b - left - 1] if b - left - 1 >= boundaries[b_idx - 1] else snapshot[b - 1]
                dst_c = snapshot[b + right] if b + right < boundaries[b_idx + 1] else snapshot[b]
                span = left + right + 1
                for off in range(-left, right + 1):
                    u = (off + left + 0.5) / float(span)
                    w = _smooth_step(u)
                    out[b + off] = src_c + (dst_c - src_c) * w

    return [0.0 if c is None else _cents_to_hz(c) for c in out]


def extract_prompt_f0(voice_wav: Path, fallback_prompt: dict) -> dict:
    """Extract a real 50 Hz F0 contour for the reference prompt when available.

    Checks a sidecar `<voice_wav>.f0.npy` (or `<stem>_f0.npy`) first, then tries
    `pyworld` if installed in the SoulX venv. Falls back cleanly to
    `prompt_with_f0(fallback_prompt)` when neither is available.
    """
    from_score = prompt_with_f0(fallback_prompt)

    def on_score_frames(f0) -> dict:
        # SoulX cuts the reference to its pitch curve's length, in score control too,
        # so keep the score's frame count whichever way the pitch was read.
        frames = len(from_score.get("f0", [])) or len(f0)
        return {**fallback_prompt, "f0": ([float(x) for x in f0] + [0.0] * frames)[:frames]}

    sidecars = [
        voice_wav.with_name(voice_wav.name + ".f0.npy"),
        voice_wav.with_name(voice_wav.stem + "_f0.npy"),
    ]
    for sc in sidecars:
        if sc.is_file():
            try:
                import numpy as np
                arr = np.load(str(sc)).astype(float).flatten()
                if len(arr) > 0 and any(x > 0.0 for x in arr):
                    return on_score_frames(arr)
            except Exception:
                pass

    try:
        import numpy as np
        import pyworld as pw
        import soundfile as sf
        audio, sr = sf.read(str(voice_wav), dtype="float64")
        if audio.ndim > 1:
            audio = audio.mean(axis=1)
        if sr != SAMPLE_RATE:
            new_len = max(1, int(round(len(audio) * SAMPLE_RATE / sr)))
            audio = np.interp(np.linspace(0, len(audio) - 1, new_len), np.arange(len(audio)), audio)
        f0_pw, t = pw.harvest(audio, SAMPLE_RATE, frame_period=20.0)
        f0_pw = pw.stonemask(audio, f0_pw, t, SAMPLE_RATE)
        f0_vals = [float(x) if (math.isfinite(x) and x > 0.0) else 0.0 for x in f0_pw]
        if any(x > 0.0 for x in f0_vals):
            return on_score_frames(f0_vals)
    except Exception:
        pass

    return from_score


def phrase_to_soulx_meta(phrase: dict, g2p_fn, index: str = "phrase", start_ms: int = 0) -> dict:
    """Convert a NeoMusic VoicePhrase into one SoulX-Singer metadata entry."""
    notes = phrase["notes"]
    # First resolve phonemes for every syllable note, grouping hyphen-joined chains.
    syllable_phones = {}
    i = 0
    while i < len(notes):
        note = notes[i]
        if note["kind"] != "syllable":
            i += 1
            continue
        if "phones" in note:
            syllable_phones[i] = note["phones"]
            i += 1
            continue
        chain = [i]
        while notes[chain[-1]].get("hyphen", False):
            # Advance past any holds attached to the current syllable to find the next syllable.
            j = chain[-1] + 1
            while j < len(notes) and notes[j]["kind"] == "hold":
                j += 1
            if j < len(notes) and notes[j]["kind"] == "syllable":
                chain.append(j)
            else:
                break
        if len(chain) == 1:
            syllable_phones[chain[0]] = lookup_word_phonemes(g2p_fn, notes[chain[0]].get("word", ""))
        else:
            full_word = "".join(notes[idx].get("word", "") for idx in chain)
            full_phones = lookup_word_phonemes(g2p_fn, full_word)
            split = split_syllable_phonemes(full_phones, len(chain))
            if split is not None:
                for idx, chunk in zip(chain, split):
                    syllable_phones[idx] = chunk
            else:
                for idx in chain:
                    syllable_phones[idx] = lookup_word_phonemes(g2p_fn, notes[idx].get("word", ""))
        i = chain[-1] + 1

    text, phone, pitch, kind, dur = [], [], [], [], []
    for idx, note in enumerate(notes):
        dur.append(f"{float(note['duration']):.3f}")
        k = note["kind"]
        if k == "rest":
            text.append("<SP>")
            phone.append("<SP>")
            pitch.append("0")
            kind.append("1")
        elif k == "hold":
            if not text or text[-1] == "<SP>":
                raise ValueError("hold note must follow a syllable")
            text.append(text[-1])
            phone.append(phone[-1])
            pitch.append(str(int(note["midi"])))
            kind.append("3")
        elif k == "syllable":
            word = note.get("word", "")
            ph = syllable_phones[idx]
            text.append(word)
            phone.append("en_" + "-".join(ph))
            pitch.append(str(int(note["midi"])))
            kind.append("2")
        else:
            raise ValueError(f"unknown note kind: {k}")

    total_ms = round(sum(float(d) for d in dur) * 1000)
    f0_vals = phrase.get("f0", [])
    f0_str = " ".join(f"{float(v):.2f}" for v in f0_vals) if f0_vals else ""
    return {
        "index": index,
        "language": phrase.get("language", "English"),
        "time": [start_ms, start_ms + total_ms],
        "duration": " ".join(dur),
        "text": " ".join(text),
        "phoneme": " ".join(phone),
        "note_pitch": " ".join(pitch),
        "note_type": " ".join(kind),
        "f0": f0_str,
    }


def write_wav_atomic(dest: Path, samples_int16: bytes, sample_rate: int = SAMPLE_RATE) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", suffix=".wav", dir=str(dest.parent))
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        with wave.open(str(tmp_path), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(sample_rate)
            wf.writeframes(samples_int16)
        os.replace(tmp_path, dest)
    except Exception:
        if tmp_path.exists():
            tmp_path.unlink()
        raise


def copy_atomic(src: Path, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", suffix=".wav", dir=str(dest.parent))
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        shutil.copyfile(src, tmp_path)
        os.replace(tmp_path, dest)
    except Exception:
        if tmp_path.exists():
            tmp_path.unlink()
        raise


def synthesize_mock(phrase: dict, seed: int, dest: Path) -> None:
    """Deterministic stdlib-only synth for tests and offline verification."""
    rng = random.Random(seed)
    phase = rng.uniform(0.0, 2.0 * math.pi)
    frames = bytearray()
    f0 = phrase.get("f0") or []
    if phrase.get("control") == "melody" and f0:
        hop = SAMPLE_RATE // 50  # 480 samples per 20 ms frame
        amp = 0.25 + 0.05 * rng.random()
        for hz in f0:
            f = float(hz)
            if f <= 0.0:
                frames.extend(b"\x00\x00" * hop)
            else:
                step = 2.0 * math.pi * f / SAMPLE_RATE
                for _ in range(hop):
                    val = int(max(-32767, min(32767, round(32767.0 * amp * math.sin(phase)))))
                    frames.extend(struct.pack("<h", val))
                    phase += step
        write_wav_atomic(dest, bytes(frames), SAMPLE_RATE)
        return
    for note in phrase["notes"]:
        n_samples = max(1, int(round(float(note["duration"]) * SAMPLE_RATE)))
        if note["kind"] == "rest":
            frames.extend(b"\x00\x00" * n_samples)
        else:
            midi = int(note["midi"])
            hz = 440.0 * (2.0 ** ((midi - 69) / 12.0))
            amp = 0.25 + 0.05 * rng.random()
            step = 2.0 * math.pi * hz / SAMPLE_RATE
            for i in range(n_samples):
                env = min(1.0, i / 120.0, (n_samples - 1 - i) / 120.0) if n_samples > 240 else 1.0
                val = int(max(-32767, min(32767, round(32767.0 * amp * env * math.sin(phase)))))
                frames.extend(struct.pack("<h", val))
                phase += step
    write_wav_atomic(dest, bytes(frames), SAMPLE_RATE)


def soulx_paths(soulx_dir: Path) -> dict:
    repo = soulx_dir / "SoulX-Singer"
    return {
        "repo": repo,
        "venv_python": soulx_dir / "venv" / "bin" / "python",
        "model": repo / "pretrained_models" / "SoulX-Singer" / "model.pt",
        "config": repo / "soulxsinger" / "config" / "soulxsinger.yaml",
        "phoneset": repo / "soulxsinger" / "utils" / "phoneme" / "phone_set.json",
    }


def validate_soulx_install(paths: dict) -> None:
    missing = [str(paths[k]) for k in ("repo", "model", "config", "phoneset") if not paths[k].exists()]
    if missing:
        raise SystemExit(
            "the singer (SoulX-Singer) is not installed, or not completely. Missing:\n  "
            + "\n  ".join(missing)
            + "\n" + INSTALL_HINT
            + "\nIf it is somewhere else, set NEOMUSIC_SINGER_HOME to its folder."
        )


def maybe_reexec_venv(venv_python: Path) -> None:
    try:
        import torch  # noqa: F401
        import g2p_en  # noqa: F401
        return
    except ImportError:
        pass
    if venv_python.exists() and Path(sys.executable).resolve() != venv_python.resolve():
        os.execv(str(venv_python), [str(venv_python), *sys.argv])
    raise SystemExit(
        f"SoulX-Singer Python dependencies (torch, g2p_en) are not available in {sys.executable}"
        + (f" and venv was not found at {venv_python}" if not venv_python.exists() else "")
        + "\n" + INSTALL_HINT
    )


def apple_gpu_can_sing(torch) -> bool:
    """Whether the Apple GPU can run the whole model.

    Its vocoder multiplies complex numbers and inverts a Fourier transform, which
    PyTorch 2.2 reports a GPU for but can't do there. So try exactly that.
    """
    try:
        if not torch.backends.mps.is_available():
            return False
        ones = torch.ones(4, 9, device="mps")
        wave = torch.polar(ones, ones)
        return bool(torch.isfinite(torch.fft.irfft(wave * wave, 16, norm="backward")).all())
    except (AttributeError, NotImplementedError, RuntimeError, TypeError):
        return False


def choose_device(device: str, torch) -> str:
    if device != "auto":
        return device
    return "mps" if apple_gpu_can_sing(torch) else "cpu"


@contextmanager
def noise_from_cpu(torch):
    """Draw the model's starting noise on the CPU, whose generator the seed fixes."""
    device_randn = torch.randn

    def cpu_randn(*size, device=None, **kwargs):
        noise = device_randn(*size, device="cpu", **kwargs)
        return noise if device is None else noise.to(device)

    torch.randn = cpu_randn
    try:
        yield
    finally:
        torch.randn = device_randn


@contextmanager
def weights_read_from_disk(torch):
    """Let the loader read the 2.8 GB of weights as it copies them into the model, instead
    of holding all of them a second time, which a machine with 6 GB of memory can't."""
    load = torch.load
    torch.load = lambda *args, **kwargs: load(*args, **{"mmap": True, **kwargs})
    try:
        yield
    finally:
        torch.load = load


def synthesize_soulx_batch(
    paths: dict,
    device: str,
    voice_wav: Path,
    voice_prompt: dict,
    misses: list,
) -> None:
    """Load SoulX-Singer once and synthesize every cache-miss phrase deterministically.

    `voice_prompt` and each phrase carry the pitch curves to sing from, as `run_request`
    keyed them.
    """
    maybe_reexec_venv(paths["venv_python"])

    repo_str = str(paths["repo"])
    if repo_str not in sys.path:
        sys.path.insert(0, repo_str)

    import numpy as np
    import soundfile as sf
    import torch
    import torchaudio
    from g2p_en import G2p
    from cli.inference import build_model
    from soulxsinger.utils import data_processor as soulx_data
    from soulxsinger.utils.file_utils import load_config

    def load_wav(path, rate):
        # torchaudio.load needs the FFmpeg libraries since 2.9; soundfile reads the same samples.
        sound, had = sf.read(path, dtype="float32", always_2d=True)
        wave_data = torch.from_numpy(sound.T.copy())
        if had != rate:
            wave_data = torchaudio.functional.resample(wave_data, had, rate)
        return wave_data.mean(dim=0, keepdim=True)

    soulx_data.load_wav = load_wav
    device = choose_device(device, torch)
    print(f"singing {len(misses)} line(s) on {'the Apple GPU' if device == 'mps' else device}")

    config = load_config(str(paths["config"]))
    with weights_read_from_disk(torch):
        model = build_model(
            model_path=str(paths["model"]),
            config=config,
            device=device,
            use_fp16=False,
        )
    data_processor = soulx_data.DataProcessor(
        hop_size=config.audio.hop_size,
        sample_rate=config.audio.sample_rate,
        phoneset_path=str(paths["phoneset"]),
        device=device,
    )
    g2p = G2p()
    prompt_meta = phrase_to_soulx_meta(voice_prompt, g2p, index="prompt")
    infer_prompt_data = data_processor.process(prompt_meta, str(voice_wav))

    for item in misses:
        phrase = item["phrase"]
        seed = item["seed"]
        dest = item["cache_path"]
        control = phrase.get("control", "score")

        random.seed(seed)
        np.random.seed(seed)
        torch.manual_seed(seed)
        if torch.cuda.is_available():
            torch.cuda.manual_seed_all(seed)

        target_meta = phrase_to_soulx_meta(phrase, g2p, index=phrase.get("id", "phrase"))
        infer_target_data = data_processor.process(target_meta, None)
        infer_data = {"prompt": infer_prompt_data, "target": infer_target_data}
        # SoulX silently replaces BOTH contours with zeros if either is absent.
        if control == "melody":
            for role, data in infer_data.items():
                if data["f0"] is None or not (data["f0"] > 0).any().item():
                    raise ValueError(f"melody control requires voiced {role} F0 frames")

        with torch.no_grad(), noise_from_cpu(torch):
            generated_audio = model.infer(
                infer_data,
                auto_shift=False,
                pitch_shift=0,
                n_steps=config.infer.n_steps,
                cfg=config.infer.cfg,
                control=control,
                use_fp16=False,
            )

        audio = generated_audio.squeeze().cpu().numpy().astype(np.float32)
        dest.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", suffix=".wav", dir=str(dest.parent))
        os.close(fd)
        tmp_path = Path(tmp_name)
        try:
            # Preserve vocoder peaks above unity until NeoMusic masters the mix.
            sf.write(str(tmp_path), audio, config.audio.sample_rate, subtype="FLOAT")
            os.replace(tmp_path, dest)
        except Exception:
            if tmp_path.exists():
                tmp_path.unlink()
            raise


def run_request(
    request: dict,
    cache_dir: Path,
    soulx_dir: Path,
    backend: str,
    device_override: str = None,
    humanize_f0: bool = None,
) -> dict:
    if request.get("version") != 1:
        raise SystemExit(f"unsupported voice request version: {request.get('version')}")
    engine = request.get("engine", "soulx-singer")
    device = device_override or request.get("device") or os.environ.get("NEOMUSIC_SINGER_DEVICE") or "auto"
    if humanize_f0 is None:
        env_h = os.environ.get("NEOMUSIC_F0_HUMANIZE")
        if env_h is not None:
            humanize_f0 = env_h.strip().lower() not in ("0", "false", "no", "off")
        else:
            humanize_f0 = bool(request.get("humanize_f0", True))
    voice = request.get("voice")
    if not isinstance(voice, dict) or "wav" not in voice or "prompt" not in voice:
        raise SystemExit("voice request must include voice.wav and voice.prompt")
    voice_wav = Path(voice["wav"])
    if not voice_wav.is_file():
        raise SystemExit(f"voice reference audio not found: {voice_wav}")
    voice_prompt = voice["prompt"]
    phrases = request.get("phrases")
    if not isinstance(phrases, list):
        raise SystemExit("voice request must include a list of phrases")

    if backend == "mock":
        weights_fp = "mock-weights"
        paths = None
    elif backend == "soulx":
        paths = soulx_paths(soulx_dir)
        validate_soulx_install(paths)
        weights_fp = weights_fingerprint(paths["model"])
    else:
        raise SystemExit(f"unknown backend: {backend}")

    voice_wav_hash = file_sha256(voice_wav)
    cache_dir.mkdir(parents=True, exist_ok=True)

    # Read the voice's pitch before any key is made: a reading that fails or changes
    # must not be cached under the same key as one that worked.
    reference = voice_prompt
    if any(phrase.get("control") == "melody" for phrase in phrases):
        reference = extract_prompt_f0(voice_wav, voice_prompt) if humanize_f0 else prompt_with_f0(voice_prompt)

    planned = []
    misses = []
    for idx, phrase in enumerate(phrases):
        pid = phrase.get("id", f"phrase-{idx}")
        key_parts = (ENGINE_VERSION, weights_fp, voice_wav_hash, voice_prompt, phrase, KEY_DEVICE)
        h = phrase_cache_key(*key_parts)
        seed = seed_from_hash(h)
        if phrase.get("control") == "melody":
            if humanize_f0 and phrase.get("f0"):
                phrase = {**phrase, "f0": humanize_f0_contour(phrase["f0"], seed=seed)}
            h = phrase_cache_key(*key_parts, pitch_curves=[phrase.get("f0", []), reference.get("f0", [])])
        cache_path = cache_dir / f"{h}.wav"
        cached = cache_path.is_file() and cache_path.stat().st_size > 44
        entry = {
            "id": pid,
            "phrase": phrase,
            "hash": h,
            "seed": seed,
            "cache_path": cache_path,
            "cached": cached,
            "output": phrase.get("output"),
        }
        planned.append(entry)
        if not cached:
            misses.append(entry)

    if misses:
        if backend == "mock":
            for item in misses:
                synthesize_mock(item["phrase"], item["seed"], item["cache_path"])
        else:
            synthesize_soulx_batch(paths, device, voice_wav, reference, misses)

    results = []
    for item in planned:
        if item["output"]:
            copy_atomic(item["cache_path"], Path(item["output"]))
        results.append({
            "id": item["id"],
            "hash": item["hash"],
            "seed": item["seed"],
            "wav": str(item["cache_path"]),
            "cached": item["cached"],
        })

    return {
        "version": 1,
        "engine": engine,
        "cache_dir": str(cache_dir),
        "phrases": results,
    }


def speech_response(request, cache_dir, mock=False):
    """Cache natural speech independently of its scored onset and available time."""
    backend = "mock" if mock else os.environ.get("NEOMUSIC_SPEECH_BACKEND") or (
        "say" if sys.platform == "darwin" else "espeak-ng")
    speaker = os.environ.get("NEOMUSIC_SPEAKER", "")
    if backend not in ("say", "espeak-ng") and not mock:
        raise SystemExit(f"unknown speech backend {backend!r}; choose say or espeak-ng")
    program = None if mock else shutil.which(backend)
    if not mock and not program:
        raise SystemExit(f"speech backend {backend} is missing; install it or set NEOMUSIC_SPEECH_BACKEND")
    version = "fixture-v1" if mock else [program, os.stat(program).st_mtime_ns, platform.platform()]
    if backend == "say" and speaker:
        listing = subprocess.run([program, "-v", "?"], check=True, capture_output=True, text=True)
        if not any(line.startswith(speaker + " ") for line in listing.stdout.splitlines()):
            raise SystemExit(f"speech voice {speaker!r} is unavailable; list installed voices with say -v '?'")
    folder = cache_dir / "speech"
    folder.mkdir(parents=True, exist_ok=True)
    results = []
    for phrase in request["phrases"]:
        text = phrase["text"]
        key = hashlib.sha256(json.dumps(["speech-v1", backend, version, speaker, text]).encode()).hexdigest()
        dest = folder / (key + ".wav")
        cached = dest.is_file()
        if not cached:
            with tempfile.TemporaryDirectory(dir=folder) as scratch:
                output = Path(scratch) / "voice.wav"
                if mock:
                    with wave.open(str(output), "wb") as stream:
                        stream.setparams((1, 2, 16000, 0, "NONE", ""))
                        stream.writeframes(bytes(8000))
                else:
                    voice = ["-v", speaker] if speaker else []
                    cmd = ([program, *voice, "-o", str(output), "--file-format=WAVE", "--data-format=LEI16@24000", "-f", "-"]
                           if backend == "say" else [program, *voice, "-w", str(output), "--stdin"])
                    done = subprocess.run(cmd, input=text, text=True, capture_output=True)
                    if done.returncode:
                        raise SystemExit(f"{backend} failed for speaker {speaker or '(default)'}: {done.stderr.strip()}")
                with wave.open(str(output), "rb") as stream:
                    if not stream.getnframes():
                        raise SystemExit(f"{backend} produced empty speech; check the selected voice")
                os.replace(output, dest)
        results.append(dict(id=phrase["id"], hash=key, seed=0, wav=str(dest), cached=cached))
    return dict(version=1, engine="speech", cache_dir=str(folder), phrases=results)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="NeoMusic singing runner with deterministic seeding and phrase cache.")
    parser.add_argument("--request", required=True, help="Path to JSON request file, or '-' for stdin.")
    parser.add_argument("--cache-dir", default=None, help="Directory for cached phrase WAVs.")
    parser.add_argument("--soulx-dir", default=None, help="SoulX-Singer installation directory.")
    parser.add_argument("--device", default=None, help="auto (the Apple GPU if it can sing, else the CPU; the default), cpu, mps or cuda.")
    parser.add_argument("--backend", choices=("soulx", "mock"), default="soulx", help="Synthesis backend.")
    hgroup = parser.add_mutually_exclusive_group()
    hgroup.add_argument("--humanize-f0", dest="humanize_f0", action="store_true", default=None, help="Smooth melody F0 cliffs and add subtle onset scoop/vibrato (default).")
    hgroup.add_argument("--no-humanize-f0", dest="humanize_f0", action="store_false", help="Disable F0 humanization and real prompt F0 extraction (for A/B comparisons).")
    args = parser.parse_args(argv)

    if args.request == "-":
        raw = sys.stdin.read()
    else:
        raw = Path(args.request).read_text(encoding="utf-8")
    try:
        request = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise SystemExit(f"invalid voice request JSON: {exc}")

    cache_dir = Path(args.cache_dir) if args.cache_dir else default_cache_dir()
    soulx_dir = Path(args.soulx_dir) if args.soulx_dir else default_soulx_dir()
    # The model loader and dependencies print progress on a cache miss.
    # Keep stdout exclusively for the one JSON response NeoMusic reads.
    with redirect_stdout(sys.stderr):
        if request.get("engine") == "speech":
            response = speech_response(request, cache_dir, mock=args.backend == "mock")
        else:
            response = run_request(request, cache_dir, soulx_dir, args.backend, args.device, humanize_f0=args.humanize_f0)
    json.dump(response, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
