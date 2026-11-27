"""Offline mapping and archive-integrity checks; no recordings or network required."""
import tempfile
import unittest
from pathlib import Path
import prepare


def coverage(regions):
    """How many of the regions answer each (key, velocity): by ranges, one take at a time."""
    found = {}
    for r in regions:
        a,b = (r['key'],r['key']) if 'key' in r else (r['lokey'],r['hikey'])
        for key in range(a,b+1):
            for velocity in range(r.get('lovel',1),r.get('hivel',127)+1):
                found[key,velocity] = found.get((key,velocity),0)+1
    return found


class MappingTests(unittest.TestCase):
    def test_complete_unique_key_velocity_coverage(self):
        # Only the regions that answer a note's start (a release is another test): every
        # key and strength of each instrument, exactly once; the pedal's two takes, twice.
        for name, (_, regions) in prepare.mappings().items():
            notes=[r for r in regions if r.get('trigger')!='release']
            if name.startswith('salamander-pedal'): keys, each = range(128), 2
            elif name=='salamander': keys, each = range(21,109), 1
            else: keys, each = range(40,85 if name=='meta-steel' else 84), 1
            self.assertEqual(coverage(notes),{(key,velocity):each for key in keys for velocity in range(1,128)},name)

    def test_piano_releases_answer_every_key(self):
        releases=prepare.piano_release_regions()
        self.assertEqual(len(releases),157)
        self.assertTrue(all(r['trigger']=='release' for r in releases))
        # The key's own noise: one for every key of the piano, at every strength.
        noise=[r for r in releases if r['sample'].startswith('rel')]
        self.assertEqual({r['sample']:r['key'] for r in noise},{f'rel{key-20}.wav':key for key in range(21,109)})
        self.assertTrue(all(r['volume']==-37 and r['rt_decay']==2 for r in noise))
        # The resonance left in the strings: up to D#6 two sets at every strength (loud or
        # soft by strength, and the third at every strength); above D#6 nothing.
        found=coverage([r for r in releases if not r['sample'].startswith('rel')])
        self.assertEqual(found, {(key,velocity):2 for key in range(21,89) for velocity in range(1,128)})
        loud={r['sample'] for r in releases if r['sample'].startswith('harmL')}
        self.assertEqual(loud,{f'harmL{prepare.note_name(key)}.wav' for key in prepare.RESONANCE_NOTES})
        by_note={r['pitch_keycenter']:r for r in releases if r['sample'].startswith('harmL')}
        self.assertEqual([by_note[k]['rt_decay'] for k in (21,24,27,30,33,36,39,45,51,87)],[6,6,6,7,7,7,8,8,8,9])
        self.assertTrue(all(r['volume']==-4 and r['lovel']==45 for r in by_note.values()))

    def test_guitar_maps_name_each_string(self):
        for kind in ('nylon','steel'):
            regions=prepare.guitar_regions(kind)
            groups={r['key']:r['group'] for r in regions}
            self.assertEqual([groups[k] for k in (40,44,45,49,50,54,55,58,59,63,64,83)],[6,6,5,5,4,4,3,3,2,2,1,1])

    def test_string_boundaries_and_techniques(self):
        nylon=prepare.guitar_regions('nylon')
        samples={r['key']:r['sample'] for r in nylon if r['lovel']==1}
        for key,string in [(44,'LowE'),(45,'A'),(49,'A'),(50,'D'),(55,'G'),(58,'G'),(59,'B'),(64,'HighE'),(83,'HighE')]:
            self.assertIn('_String'+string+'_',samples[key])
        self.assertTrue(all('Vel01Finger' in r['sample'] for r in prepare.guitar_regions('nylon','finger')))
        self.assertTrue(all('Finger' not in r['sample'] for r in prepare.guitar_regions('nylon','pick')))
        self.assertEqual(prepare.note_name(66,'s'),'Fs4')

    def test_piano_layers_and_roots(self):
        regions=prepare.piano_regions()
        self.assertEqual(len(regions),480)
        self.assertEqual({r['pitch_keycenter'] for r in regions},set(range(21,109,3)))
        self.assertEqual([(r['lovel'],r['hivel']) for r in regions if r['sample'].startswith('A0v')],prepare.PIANO_VELOCITIES)
        self.assertTrue(any(r['sample']=='D#4v16.wav' for r in regions))

    def test_archive_corruption_and_missing_download_fail_offline(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            source=dict(archive='test.zip',sha256='0'*64)
            with self.assertRaisesRegex(ValueError,'missing'): prepare.archive_for(source,root,False)
            (root/'test.zip').write_bytes(b'corrupt')
            with self.assertRaisesRegex(ValueError,'checksum mismatch'): prepare.archive_for(source,root,False)

    def test_maps_are_reproducible_and_paths_are_relative(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            prepare.write_maps(root)
            first={p.name:p.read_bytes() for p in root.glob('*.sfz')}
            prepare.write_maps(root)
            self.assertEqual(first,{p.name:p.read_bytes() for p in root.glob('*.sfz')})
            for body in first.values(): self.assertIn(b'default_path=neo-acoustic/',body)


if __name__=='__main__': unittest.main()
