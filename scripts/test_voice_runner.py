#!/usr/bin/env python3
"""Offline tests for voice-runner.py: phonemes, syllable splitting, seeding and phrase cache."""
import importlib.util
import io
import json
import tempfile
import unittest
import wave
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("voice_runner", Path(__file__).with_name("voice-runner.py"))
vr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vr)


def fake_g2p(word: str):
    table = {
        "morning": ["M", "AO1", "R", "N", "IH0", "NG"],
        "waterfall": ["W", "AO1", "T", "ER0", "F", "AO2", "L"],
        "the": ["DH", "AH0"],
        "tree": ["T", "R", "IY1"],
        "line": ["L", "AY1", "N"],
        "in": ["IH0", "N"],
        "short": ["SH", "AO1", "R", "T"],
        "sho": ["SH", "OW1"],
        "rt": ["R", "T"],
    }
    return table.get(word.lower(), ["AA1"])


def sample_phrase(pid="p0", word="ooh", midi=67):
    return {
        "id": pid,
        "language": "English",
        "control": "score",
        "notes": [
            {"kind": "syllable", "word": word, "hyphen": False, "midi": midi, "duration": 0.5},
            {"kind": "hold", "word": "", "hyphen": False, "midi": midi + 2, "duration": 0.5},
            {"kind": "rest", "word": "", "hyphen": False, "midi": 0, "duration": 0.25},
        ],
        "f0": [],
    }


class VoiceRunnerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.cache_dir = self.tmp / "cache"
        self.voice_wav = self.tmp / "voice.wav"
        vr.write_wav_atomic(self.voice_wav, b"\x00\x00" * 1200)
        self.prompt = sample_phrase("prompt", "ahh", 64)

    def test_a_line_sung_on_one_device_is_good_on_every_other(self):
        req = {
            "version": 1,
            "device": "cpu",
            "voice": {"wav": str(self.voice_wav), "prompt": self.prompt},
            "phrases": [sample_phrase()],
        }
        first = vr.run_request(req, self.cache_dir, self.tmp, "mock")["phrases"][0]
        for device in ("auto", "mps"):
            again = vr.run_request({**req, "device": device}, self.cache_dir, self.tmp, "mock")["phrases"][0]
            self.assertEqual((again["hash"], again["seed"], again["cached"]), (first["hash"], first["seed"], True))
        # Seeds and keys named the CPU before there was a choice; lines sung then stay good.
        self.assertEqual(vr.KEY_DEVICE, "cpu")

    def fake_torch(self, available, irfft=None):
        def missing(*args, **kwargs):
            raise NotImplementedError("aten::_fft_c2r is not implemented for MPS")

        class Tensor(float):
            def all(self):
                return True

        return SimpleNamespace(
            backends=SimpleNamespace(mps=SimpleNamespace(is_available=lambda: available)),
            ones=lambda *size, device: Tensor(1), polar=lambda a, b: Tensor(1), isfinite=lambda x: Tensor(1),
            fft=SimpleNamespace(irfft=irfft or missing),
        )

    def test_auto_takes_the_gpu_only_if_it_can_run_the_vocoder(self):
        self.assertEqual(vr.choose_device("auto", self.fake_torch(True, lambda *a, **k: 1.0)), "mps")
        self.assertEqual(vr.choose_device("auto", self.fake_torch(True)), "cpu")  # PyTorch 2.2
        self.assertEqual(vr.choose_device("auto", self.fake_torch(False)), "cpu")
        self.assertEqual(vr.choose_device("cpu", self.fake_torch(True, lambda *a, **k: 1.0)), "cpu")

    def test_noise_is_drawn_on_the_cpu_and_moved(self):
        calls = []

        class Noise:
            def to(self, device):
                calls.append(("to", device))
                return self

        def randn(*size, device=None, **kwargs):
            calls.append((size, device, kwargs))
            return Noise()

        torch = SimpleNamespace(randn=randn)
        with vr.noise_from_cpu(torch):
            torch.randn(2, 3, dtype="f32", device="mps")
            torch.randn((4,))
        self.assertEqual(calls, [((2, 3), "cpu", {"dtype": "f32"}), ("to", "mps"), (((4,),), "cpu", {})])
        self.assertIs(torch.randn, randn)

    def test_weights_are_read_from_disk_while_loading(self):
        load = lambda path, **kwargs: (path, kwargs)
        torch = SimpleNamespace(load=load)
        with vr.weights_read_from_disk(torch):
            self.assertEqual(torch.load("model.pt", map_location="cpu"), ("model.pt", {"mmap": True, "map_location": "cpu"}))
        self.assertIs(torch.load, load)

    def test_a_missing_singer_names_the_command(self):
        with self.assertRaises(SystemExit) as stopped:
            vr.validate_soulx_install(vr.soulx_paths(self.tmp))
        self.assertIn("run: neomusic singer fetch", str(stopped.exception))

    def test_model_progress_keeps_stdout_valid_json(self):
        def noisy_loader(*args, **kwargs):
            print("Model initialized.")
            return {"version": 1, "phrases": []}

        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.object(vr, "run_request", noisy_loader), patch("sys.stdin", io.StringIO("{}")):
            with redirect_stdout(stdout), redirect_stderr(stderr):
                self.assertEqual(vr.main(["--request", "-"]), 0)
        self.assertEqual(json.loads(stdout.getvalue()), {"version": 1, "phrases": []})
        self.assertIn("Model initialized.", stderr.getvalue())

    def test_score_only_reference_supplies_melody_control(self):
        prompt = sample_phrase("prompt", "ahh", 69)
        enriched = vr.prompt_with_f0(prompt)
        meta = vr.phrase_to_soulx_meta(enriched, fake_g2p, index="prompt")
        pitches = list(map(float, meta["f0"].split()))
        self.assertEqual(pitches[:25], [440.0] * 25)
        self.assertEqual(pitches[25:50], [493.88] * 25)
        self.assertEqual(pitches[50:], [0.0] * 13)
        self.assertEqual(prompt["f0"], [])
        prompt["f0"] = [440.5, 441.5]
        self.assertIs(vr.prompt_with_f0(prompt), prompt)

    def test_fillers_take_precedence_over_g2p(self):
        self.assertEqual(vr.lookup_word_phonemes(fake_g2p, "mmm"), ["M"])
        self.assertEqual(vr.lookup_word_phonemes(fake_g2p, "MM"), ["M"])
        self.assertEqual(vr.lookup_word_phonemes(fake_g2p, "hmm"), ["HH", "M"])
        self.assertEqual(vr.lookup_word_phonemes(fake_g2p, "Ooh"), ["UW1"])
        self.assertEqual(vr.lookup_word_phonemes(fake_g2p, "ahh"), ["AA1"])
        self.assertEqual(vr.lookup_word_phonemes(fake_g2p, "oh"), ["OW1"])

    def test_resolved_phones_control_rendering_and_cache_identity(self):
        phrase = sample_phrase()
        note = phrase["notes"][0]
        note.update(kind="syllable", word="read", phones=["R", "IY1", "D"])
        first = vr.canonical_phrase(phrase)
        meta = vr.phrase_to_soulx_meta(phrase, fake_g2p, index="pronounced")
        self.assertIn("en_R-IY1-D", meta["phoneme"])
        note["phones"] = ["R", "EH1", "D"]
        self.assertNotEqual(first, vr.canonical_phrase(phrase))

    def test_speech_cache_and_backend_diagnostics(self):
        request = {"phrases": [{"id": "one", "text": "Ready."}]}
        with tempfile.TemporaryDirectory() as folder:
            def run():
                return vr.speech_response(request, Path(folder), mock=True)["phrases"][0]
            first = run()
            self.assertFalse(first["cached"])
            request["phrases"][0]["id"] = "two"
            self.assertTrue(run()["cached"])
            request["phrases"][0]["text"] = "Wait."
            self.assertNotEqual(first["hash"], run()["hash"])
            with patch.dict(vr.os.environ, {"NEOMUSIC_SPEAKER": "another voice"}):
                self.assertFalse(run()["cached"])
            with patch.dict(vr.os.environ, {"NEOMUSIC_SPEECH_BACKEND": "espeak-ng"}), patch.object(vr.shutil, "which", return_value=None):
                with self.assertRaisesRegex(SystemExit, "backend espeak-ng is missing"):
                    vr.speech_response(request, Path(folder))
            with patch.dict(vr.os.environ, {"NEOMUSIC_SPEECH_BACKEND": "say", "NEOMUSIC_SPEAKER": "absent"}), patch.object(vr.shutil, "which", return_value=vr.sys.executable), patch.object(vr.platform, "platform", return_value="fixture OS"), patch.object(vr.subprocess, "run", return_value=type("Result", (), {"stdout": "Installed  en_US"})()):
                with self.assertRaisesRegex(SystemExit, "voice 'absent' is unavailable"):
                    vr.speech_response(request, Path(folder))

    def test_hyphenated_syllable_splitting(self):
        # Consonants between vowels go to the later syllable.
        self.assertEqual(
            vr.split_syllable_phonemes(["M", "AO1", "R", "N", "IH0", "NG"], 2),
            [["M", "AO1"], ["R", "N", "IH0", "NG"]],
        )
        self.assertEqual(
            vr.split_syllable_phonemes(["W", "AO1", "T", "ER0", "F", "AO2", "L"], 3),
            [["W", "AO1"], ["T", "ER0"], ["F", "AO2", "L"]],
        )
        # Fewer vowels than syllables returns None so caller falls back per piece.
        self.assertIsNone(vr.split_syllable_phonemes(["SH", "AO1", "R", "T"], 2))

    def test_phrase_to_soulx_meta_handles_holds_rests_and_hyphens(self):
        phrase = {
            "id": "line1",
            "language": "English",
            "control": "score",
            "notes": [
                {"kind": "syllable", "word": "ooh", "hyphen": False, "midi": 67, "duration": 1.0},
                {"kind": "hold", "word": "", "hyphen": False, "midi": 69, "duration": 0.5},
                {"kind": "rest", "word": "", "hyphen": False, "midi": 0, "duration": 0.5},
                {"kind": "syllable", "word": "morn", "hyphen": True, "midi": 64, "duration": 0.5},
                {"kind": "syllable", "word": "ing", "hyphen": False, "midi": 64, "duration": 1.0},
                {"kind": "syllable", "word": "mmm", "hyphen": False, "midi": 62, "duration": 1.0},
            ],
            "f0": [],
        }
        meta = vr.phrase_to_soulx_meta(phrase, fake_g2p, index="line1")
        self.assertEqual(meta["text"], "ooh ooh <SP> morn ing mmm")
        self.assertEqual(meta["phoneme"], "en_UW1 en_UW1 <SP> en_M-AO1 en_R-N-IH0-NG en_M")
        self.assertEqual(meta["note_pitch"], "67 69 0 64 64 62")
        self.assertEqual(meta["note_type"], "2 3 1 2 2 2")
        self.assertEqual(meta["time"], [0, 4500])

    def test_deterministic_seeding_and_phrase_cache(self):
        req = {
            "version": 1,
            "engine": "soulx-singer",
            "device": "cpu",
            "voice": {"wav": str(self.voice_wav), "prompt": self.prompt},
            "phrases": [sample_phrase("p0", "ooh", 67), sample_phrase("p1", "ahh", 69)],
        }
        res1 = vr.run_request(req, self.cache_dir, self.tmp, "mock")
        self.assertEqual([p["cached"] for p in res1["phrases"]], [False, False])
        wav0_bytes = Path(res1["phrases"][0]["wav"]).read_bytes()
        with wave.open(res1["phrases"][0]["wav"], "rb") as wf:
            self.assertEqual(wf.getframerate(), 24000)
            self.assertEqual(wf.getnchannels(), 1)
            self.assertGreater(wf.getnframes(), 0)

        # Second identical request hits cache for both phrases.
        res2 = vr.run_request(req, self.cache_dir, self.tmp, "mock")
        self.assertEqual([p["cached"] for p in res2["phrases"]], [True, True])
        self.assertEqual(res1["phrases"][0]["hash"], res2["phrases"][0]["hash"])
        self.assertEqual(res1["phrases"][0]["seed"], res2["phrases"][0]["seed"])
        self.assertEqual(Path(res2["phrases"][0]["wav"]).read_bytes(), wav0_bytes)

        # Editing phrase 1 invalidates only phrase 1; phrase 0 stays cached.
        req_edited = json.loads(json.dumps(req))
        req_edited["phrases"][1]["notes"][0]["midi"] = 72
        res3 = vr.run_request(req_edited, self.cache_dir, self.tmp, "mock")
        self.assertEqual([p["cached"] for p in res3["phrases"]], [True, False])
        self.assertEqual(res3["phrases"][0]["hash"], res1["phrases"][0]["hash"])
        self.assertNotEqual(res3["phrases"][1]["hash"], res1["phrases"][1]["hash"])

        # Re-rendering into a fresh cache produces byte-identical audio (deterministic seed).
        fresh_cache = self.tmp / "cache2"
        res_fresh = vr.run_request(req, fresh_cache, self.tmp, "mock")
        self.assertEqual(Path(res_fresh["phrases"][0]["wav"]).read_bytes(), wav0_bytes)

        # Changing voice.wav invalidates the cache.
        vr.write_wav_atomic(self.voice_wav, b"\x01\x00" * 1200)
        res_new_voice = vr.run_request(req, self.cache_dir, self.tmp, "mock")
        self.assertEqual([p["cached"] for p in res_new_voice["phrases"]], [False, False])
        self.assertNotEqual(res_new_voice["phrases"][0]["hash"], res1["phrases"][0]["hash"])

    def test_melody_control_f0_and_cache_sensitivity(self):
        # 20 frames (0.4 s at 50 Hz): 10 voiced frames rising 261->330 Hz, 5 silent (0.0), 5 voiced at 392 Hz.
        f0_a = [261.63 + i * 7.0 for i in range(10)] + [0.0] * 5 + [392.0] * 5
        f0_b = [261.63 + i * 10.0 for i in range(10)] + [0.0] * 5 + [440.0] * 5
        p_a = sample_phrase("mel0", "ooh", 60)
        p_a["control"] = "melody"
        p_a["f0"] = f0_a
        p_b = json.loads(json.dumps(p_a))
        p_b["f0"] = f0_b

        meta = vr.phrase_to_soulx_meta(p_a, fake_g2p, index="mel0")
        self.assertEqual(len(meta["f0"].split()), 20)

        req_a = {
            "version": 1,
            "engine": "soulx-singer",
            "device": "cpu",
            "voice": {"wav": str(self.voice_wav), "prompt": self.prompt},
            "phrases": [p_a],
        }
        req_b = json.loads(json.dumps(req_a))
        req_b["phrases"] = [p_b]

        res_a = vr.run_request(req_a, self.cache_dir, self.tmp, "mock")
        res_b = vr.run_request(req_b, self.cache_dir, self.tmp, "mock")
        self.assertFalse(res_a["phrases"][0]["cached"])
        self.assertFalse(res_b["phrases"][0]["cached"])
        self.assertNotEqual(res_a["phrases"][0]["hash"], res_b["phrases"][0]["hash"])
        with wave.open(res_a["phrases"][0]["wav"], "rb") as wf:
            # 20 frames * (24000 / 50) = 9600 samples.
            self.assertEqual(wf.getnframes(), 9600)
            raw = wf.readframes(9600)
            # Silent middle region (frames 10..14 -> samples 4800..7200) is zero.
            self.assertEqual(raw[4800 * 2 : 7200 * 2], b"\x00\x00" * 2400)
        self.assertNotEqual(
            Path(res_a["phrases"][0]["wav"]).read_bytes(),
            Path(res_b["phrases"][0]["wav"]).read_bytes(),
        )

    def test_humanize_f0_smooths_steps_and_preserves_rests(self):
        # 20 frames at 261.63 Hz (C4), 20 frames at 392.00 Hz (G4), 10 rest frames (0.0), 40 sustained frames at 329.63 Hz (E4).
        f0 = [261.63] * 20 + [392.00] * 20 + [0.0] * 10 + [329.63] * 40
        out = vr.humanize_f0_contour(f0, seed=42)
        self.assertEqual(len(out), len(f0))
        # Unvoiced frames remain exactly 0.0.
        self.assertEqual(out[40:50], [0.0] * 10)
        # Onset after rest starts slightly flat (gentle scoop).
        self.assertLess(out[0], 261.63)
        self.assertLess(out[50], 329.63)
        # Jump at frame 20 (C4 -> G4) now passes through intermediate pitches.
        self.assertGreater(out[19], 261.63 + 5.0)
        self.assertLess(out[20], 392.00 - 5.0)
        # Sustained flat E4 note gets subtle delayed vibrato (not dead flat).
        tail = out[68:90]
        self.assertGreater(max(tail) - min(tail), 1.5)
        self.assertLess(max(tail) - min(tail), 12.0)

    def test_humanize_f0_leaves_authored_vibrato_alone(self):
        import math
        # 40 frames with authored +/-35 cent vibrato at 4 Hz.
        f0 = [440.0 * (2.0 ** ((35.0 * math.sin(2.0 * math.pi * 4.0 * i / 50.0)) / 1200.0)) for i in range(40)]
        out = vr.humanize_f0_contour(f0, seed=7)
        # After the brief onset scoop, authored vibrato values match closely.
        for i in range(10, 40):
            self.assertAlmostEqual(out[i], f0[i], places=4)

    def melody_and_score_request(self):
        melody = {**sample_phrase("h0", "ooh", 60), "control": "melody", "f0": [261.63] * 15 + [392.0] * 15}
        return {
            "version": 1,
            "engine": "soulx-singer",
            "device": "cpu",
            "voice": {"wav": str(self.voice_wav), "prompt": self.prompt},
            "phrases": [melody, sample_phrase("p1", "ahh", 69)],
        }

    def test_humanize_toggle_changes_only_melody_phrases(self):
        req = self.melody_and_score_request()
        on = vr.run_request(req, self.cache_dir, self.tmp, "mock", humanize_f0=True)["phrases"]
        off = vr.run_request(req, self.cache_dir, self.tmp, "mock", humanize_f0=False)["phrases"]
        self.assertNotEqual(on[0]["hash"], off[0]["hash"])
        self.assertNotEqual(Path(on[0]["wav"]).read_bytes(), Path(off[0]["wav"]).read_bytes())
        # Score control reads no pitch curve, so its phrase isn't sung again.
        self.assertEqual(on[1]["hash"], off[1]["hash"])
        self.assertEqual([p["cached"] for p in off], [False, True])
        # Same seeds: the two settings differ by the shaping alone.
        self.assertEqual([p["seed"] for p in on], [p["seed"] for p in off])

    def test_reference_pitch_is_part_of_melody_keys(self):
        # The voice's pitch can change without voice.wav changing: a new sidecar, or
        # pyworld missing on one run and there on the next.
        def sing(reference_hz):
            reading = {**self.prompt, "f0": [reference_hz] * 63}
            with patch.object(vr, "extract_prompt_f0", lambda *args: reading):
                return vr.run_request(self.melody_and_score_request(), self.cache_dir, self.tmp, "mock")["phrases"]

        first, second, again = sing(220.0), sing(221.0), sing(220.0)
        self.assertEqual([p["cached"] for p in second], [False, True])
        self.assertEqual([p["cached"] for p in again], [True, True])
        self.assertEqual([p["seed"] for p in first], [p["seed"] for p in second])

    def test_extract_prompt_f0_falls_back_cleanly(self):
        # No sidecar and silent/minimal wav -> falls back to score-derived F0.
        prompt = sample_phrase("prompt", "ahh", 69)
        res = vr.extract_prompt_f0(self.voice_wav, prompt)
        self.assertTrue(any(x > 0.0 for x in res["f0"]))

    @unittest.skipUnless(importlib.util.find_spec("numpy"), "reading a sidecar needs numpy")
    def test_reference_pitch_keeps_the_score_frame_count(self):
        import numpy as np
        frames = len(vr.prompt_with_f0(self.prompt)["f0"])
        for length in (frames - 5, frames + 5):
            np.save(self.voice_wav.with_name("voice.wav.f0.npy"), np.full(length, 220.0))
            f0 = vr.extract_prompt_f0(self.voice_wav, self.prompt)["f0"]
            self.assertEqual((len(f0), f0[0]), (frames, 220.0))


if __name__ == "__main__":
    unittest.main()
