#!/usr/bin/env python3
"""Export the original Rayon Classics pack as native format-21 data via LOOM's host."""
import argparse
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

IOS = Path(__file__).resolve().parent
sys.path.insert(0, str(IOS.parent / 'firmware/loom-8/tools'))
import loom_presets as native
from presets.lib import RO_RATIOS

RATIOS = [.5, 2/3, .75, 1.25, 4/3, 2**.5, 1.5, 1.75, 2, 2.5, 3, 3.5, 4, 5, 7, 8]
# name, role, voice, (index, ratio, feedback, tine), ADSR, (index fall, floor, keyscale),
# (filter cutoff, room), (ops mode, ratio, depth, feedback), description
PATCHES = [
    ('Studio Tine', 'Keys', 'poly', (70, 1, 4, 88), (0, 101, 0, 71), (59, 24, 58), (115, 15), ('stack', 2, 26, 0), 'Bright tine piano with a velocity-sensitive strike.'),
    ('Velvet EP', 'Keys', 'poly', (38, 1, 0, 24), (2, 110, 0, 89), (73, 12, 62), (91, 31), ('layer', 2, 12, 0), 'Soft electric piano with a quiet octave layer.'),
    ('Dyno Spark', 'Keys', 'poly', (56, 1, 0, 106), (0, 99, 0, 72), (32, 20, 45), (125, 19), ('layer', 3, 33, 0), 'Bright bell overtones and a quick tine attack.'),
    ('Reed Suit', 'Keys', 'poly', (76, 2, 17, 10), (1, 92, 0, 54), (56, 35, 39), (92, 11), ('stack', 1, 30, 23), 'Mid-forward reed piano with a little grit.'),
    ('Pop Clav', 'Keys', 'poly', (87, 2, 15, 13), (0, 68, 10, 34), (25, 13, 36), (120, 5), ('stack', 3, 62, 12), 'Short, bright clav for syncopated chords.'),
    ('Muted Clav', 'Keys', 'poly', (71, 1, 10, 0), (0, 61, 0, 28), (25, 16, 45), (83, 5), ('stack', 2, 39, 8), 'Damped clav with a softer top end.'),
    ('Draw Organ', 'Keys', 'poly', (32, 2, 0, 0), (1, 65, 127, 32), (0, 0, 20), (111, 18), ('layer', 2, 71, 0), 'Held organ tone with a strong octave.'),
    ('Pipe Choir', 'Keys', 'poly', (24, 1, 0, 0), (32, 73, 120, 58), (0, 0, 30), (104, 37), ('layer', 3, 56, 0), 'Slow pipe-like organ with a hollow upper layer.'),
    ('Solid Bass', 'Bass', 'mono', (88, .5, 18, 0), (0, 76, 91, 33), (33, 17, 24), (99, 0), ('stack', 1, 35, 10), 'Classic half-ratio FM bass with a short pluck.'),
    ('Slap Wire', 'Bass', 'mono', (104, 1, 21, 50), (0, 72, 48, 29), (24, 21, 38), (117, 0), ('stack', 2, 39, 30), 'Snappy slap bass with a bright string attack.'),
    ('Round Sub', 'Bass', 'mono', (22, 1, 0, 0), (3, 93, 104, 41), (48, 11, 16), (78, 0), ('stack', 1, 5, 0), 'Near-sine sub with a restrained pitch-stable attack.'),
    ('Rubber Bass', 'Bass', 'legato', (96, 1.5, 23, 0), (0, 84, 71, 35), (52, 11, 21), (86, 0), ('stack', 2, 40, 12), 'Elastic, sliding FM bass.'),
    ('Garage Low', 'Bass', 'mono', (69, 2, 15, 0), (0, 70, 53, 32), (44, 23, 27), (99, 4), ('layer', 2, 42, 0), 'Percussive organ bass for house and garage.'),
    ('Bite Bass', 'Bass', 'mono', (72, .75, 29, 0), (0, 89, 101, 41), (66, 55, 28), (98, 0), ('stack', 1.5, 81, 47), 'Feedback bite over a strong fundamental.'),
    ('Brass Hit', 'Brass', 'poly', (82, 1, 48, 0), (11, 73, 85, 49), (42, 55, 36), (109, 13), ('stack', 1, 35, 26), 'Quick, punchy FM brass for stabs.'),
    ('Gold Swell', 'Brass', 'poly', (63, 1, 42, 0), (64, 92, 112, 69), (79, 60, 34), (103, 25), ('layer', 2, 28, 18), 'Slow brass swell with octave weight.'),
    ('Soft Horn', 'Brass', 'poly', (41, 1, 19, 0), (33, 87, 102, 63), (61, 48, 33), (90, 17), ('stack', 1, 22, 8), 'Mellow horn for held chords and harmonies.'),
    ('Town Bells', 'Bell', 'poly', (58, 5, 0, 15), (0, 112, 0, 101), (107, 23, 47), (117, 46), ('layer', 3.46, 49, 0), 'Long church-bell tone with inharmonic shimmer.'),
    ('Ice Chime', 'Bell', 'poly', (49, 3.5, 0, 29), (0, 102, 0, 95), (74, 16, 58), (124, 48), ('layer', 5.19, 30, 0), 'Thin, bright chime with a spacious tail.'),
    ('Celeste', 'Bell', 'poly', (37, 3, 0, 42), (0, 93, 0, 83), (43, 9, 52), (104, 33), ('layer', 2, 26, 0), 'Soft struck keys with a quiet bell layer.'),
    ('Rosewood', 'Mallet', 'poly', (56, 4, 7, 0), (0, 73, 0, 54), (23, 0, 48), (98, 16), ('stack', 2, 19, 0), 'Short, rounded wooden mallet.'),
    ('Vibe Bar', 'Mallet', 'poly', (43, 2, 0, 19), (0, 107, 0, 88), (65, 13, 54), (107, 26), ('layer', 4, 17, 0), 'Long, soft vibraphone-like bars.'),
    ('Lite Steel', 'Mallet', 'poly', (67, 3, 5, 10), (0, 83, 0, 64), (38, 15, 48), (118, 23), ('layer', 2, 29, 0), 'Tuned metal hit with a quick decay.'),
    ('Nylon Snap', 'Pluck', 'poly', (59, 2, 5, 0), (0, 89, 0, 46), (39, 8, 49), (98, 14), ('stack', 2.5, 34, 0), 'Rounded picked-string tone.'),
    ('Koto Pick', 'Pluck', 'poly', (75, 3, 7, 18), (0, 86, 0, 52), (26, 8, 59), (117, 19), ('stack', 3, 36, 0), 'Bright, fast-decaying string pluck.'),
    ('Glass Wash', 'Pad', 'poly', (33, 2, 0, 0), (91, 99, 112, 101), (0, 0, 56), (115, 49), ('layer', 3.46, 36, 0), 'Slow glassy pad with a softly dissonant layer.'),
    ('Satin Air', 'Pad', 'poly', (30, 1, 0, 0), (85, 88, 116, 100), (0, 0, 47), (94, 40), ('layer', 2, 34, 0), 'Soft octave pad with little attack.'),
    ('FM Strings', 'Pad', 'poly', (52, 1, 24, 0), (76, 91, 110, 88), (0, 0, 43), (104, 35), ('layer', 1, 64, 16), 'Slow strings with a denser midrange.'),
    ('Pixel Solo', 'Lead', 'legato', (76, 1, 22, 0), (2, 76, 113, 42), (43, 57, 37), (119, 13), ('stack', 2, 69, 29), 'Edgy digital lead with glide.'),
    ('Air Whistle', 'Lead', 'legato', (22, 2, 0, 0), (16, 82, 108, 62), (45, 13, 22), (105, 24), ('layer', 2, 14, 0), 'Clean, soft whistle for legato lines.'),
    ('Circuit Pop', 'FX', 'poly', (107, 3.5, 31, 15), (0, 62, 0, 36), (18, 0, 21), (126, 14), ('stack', 2.76, 85, 41), 'Short, inharmonic percussion accent.'),
    ('Orbit Ring', 'FX', 'poly', (77, 2**.5, 6, 0), (26, 111, 0, 102), (92, 18, 28), (120, 54), ('layer', 5.19, 65, 24), 'Long, metallic texture for transitions.'),
]


def build(host):
    rows, sounds = [], set()
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        commands = ['wait 300', f'webtables {folder / "wire.json"}']
        for i, (name, role, voice, fm, env, sub, filt, ops, note) in enumerate(PATCHES):
            index, ratio, edge, tine = fm
            q = 0 if ratio == 1 else round((51 + (RATIOS.index(ratio) + .5) * 49 / 15.99) * 1.27)
            algorithm, harmonic, depth, feedback = ops
            knobs = dict(zip('e1 e2 e3 e4 a d s r x1 x2 x3 cut send2'.split(),
                             (index, q, edge, tine, *env, *sub, *filt), strict=True))
            knobs.update(vmode=voice, volume=94 if role == 'Bass' else 83, res=0, ftype='lp12',
                         rops=algorithm, rratio=RO_RATIOS.index(harmonic), rdepth=depth, rfb=feedback,
                         oct=1 if name in ('Round Sub', 'Garage Low') else 2,
                         porta=11 if voice == 'legato' else 0)
            commands += ['preset 2 rayon', *(f'knob 2 {k} {v}' for k, v in knobs.items()),
                         f'trkname 2 {name.lower().replace(" ", "_")}', 'usersave 2 1', f'userdump 1 {folder / str(i)}']
        xy = folder / 'pack.xy'
        xy.write_text('\n'.join(commands) + '\n')
        subprocess.run([host, xy, folder], check=True, env={**os.environ, 'LOOM_LOAD': '0'})
        engines = json.loads((folder / 'wire.json').read_text())['lists']['engine']
        for i, (name, role, _, _, _, _, _, _, note) in enumerate(PATCHES):
            payload = (folder / str(i)).read_bytes()
            assert len(payload) == 97 and payload[:4] == b'\x15\0\0\0' and engines[payload[16]] == 'rayon'
            assert native.name_of(payload[4:]) == name.lower()
            assert payload[16:] not in sounds, name
            sounds.add(payload[16:])
            rows.append(dict(payload=base64.b64encode(payload).decode(), name=name,
                             collection='Rayon Classics', role=role, note=note))
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', type=Path)
    parser.add_argument('--feed', required=True, type=Path, help='Write the initial standalone feed JSON')
    parser.add_argument('--bundle', type=Path, help='Regenerate the frozen starter pack (initial bundle only)')
    args = parser.parse_args()
    rows = build((args.host or native.host()).resolve())
    feed = dict(schema=1, revision=1, presets=rows)
    args.feed.write_text(json.dumps(feed, indent=2) + '\n')
    if args.bundle:
        table = '[\n' + ',\n'.join(json.dumps(row, separators=(',', ':')) for row in rows) + '\n]'
        args.bundle.write_text('// Generated by ios/generate-rayon-pack.py. Do not edit.\n'
                               + 'let generatedRayonPack = #"""\n' + table + '\n"""#\n')
    print(f'{len(rows)} original Rayon presets')


if __name__ == '__main__':
    main()
