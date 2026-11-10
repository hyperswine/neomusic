#!/usr/bin/env python3
"""Offline map coverage, translation and tamper tests (no sample download)."""
import importlib.util
import json
import tempfile
import unittest
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('bass_prepare', HERE / 'prepare.py')
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)


class BassTests(unittest.TestCase):
    def test_coverage_and_takes(self):
        lines = (HERE / 'fashionbass.sfz').read_text().splitlines()
        regions = [dict(t.split('=', 1) for t in line.split()[1:]) for line in lines if line.startswith('<region>')]
        lock = json.loads((HERE / 'source.json').read_text())
        self.assertEqual(len(regions), 285)
        self.assertEqual({r['sample'] for r in regions}, set(lock['files']) - {'readme.txt', 'fashionbass_clean.sfz'})
        for key in range(12, 73):
            for vel in range(1, 128):
                for take in range(1, 4):
                    matches = [r for r in regions if int(r['lokey']) <= key <= int(r['hikey'])
                               and int(r['lovel']) <= vel <= int(r['hivel']) and int(r['seq_position']) == take]
                    self.assertEqual(len(matches), 1, (key, vel, take))

    def test_translation(self):
        text = '<group> lokey=24 hikey=26 pitch_keycenter=24\n'
        text += '<region> sample=notes\\c1_p_rr2.wav lovel=41 hivel=65 lorand=0.333 hirand=0.666\n'
        text += '<group> lokey=84 hikey=84 pitch_keycenter=84\n<region> sample=noises/noise_rr1.wav'
        r, = p.regions(text)
        self.assertEqual((r['lokey'], r['hikey'], r['lovel'], r['hivel'], r['seq_position']), (24, 26, 41, 65, 2))
        for bad in ['<region> sample=../outside.wav', '<group> mystery=1', '<curve>']:
            with self.assertRaises(ValueError):
                p.regions(bad)

    def test_checksums_before_extract(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            archive = root / 'bad.zip'
            archive.write_bytes(b'not an archive')
            with self.assertRaisesRegex(ValueError, 'checksum'):
                p.prepare(archive, root / 'samples', root / 'maps', {'sha256': '0'*64})
            self.assertFalse((root / 'samples').exists())
            with zipfile.ZipFile(archive, 'w') as z:
                z.writestr('Fashionbass/fashionbass_clean.sfz', '<group> lokey=24 hikey=24 pitch_keycenter=24 <region> sample=notes/c1_p_rr1.wav')
                z.writestr('Fashionbass/readme.txt', 'credit')
                z.writestr('Fashionbass/notes/c1_p_rr1.wav', 'damaged')
            lock = {'sha256': p.digest(archive), 'files': {n: '0'*64 for n in ['fashionbass_clean.sfz', 'readme.txt', 'notes/c1_p_rr1.wav']}}
            with self.assertRaisesRegex(ValueError, 'file checksum'):
                p.prepare(archive, root / 'samples', root / 'maps', lock)
            self.assertFalse((root / 'maps' / 'fashionbass.sfz').exists())


if __name__ == '__main__':
    unittest.main()
