#!/usr/bin/env python3
"""Build Bellows and Jacquard format-21 packs with the LOOM host, plus original wavetable WAVs."""
import argparse
import base64
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import zipfile

IOS = Path(__file__).resolve().parent
sys.path.insert(0, str(IOS.parent / 'firmware/loom-8/tools'))
import loom_presets as native
from presets.lib import ME_TARGETS

# Three treatments of each Bellows registration. Native knob values are 1…8.
# name, role, (stops, pedal, depth, rate), (attack, decay, sustain, release), cutoff, (echo, room), description
ORGANS = (
    ('Bright Combo', 'Keys', (1, 1, 2, 5), (0, 67, 120, 32), 119, (0, 10), 'Bright transistor combo with a shallow shimmer.'),
    ('Night Arcade', 'Lead', (1, 2, 5, 7), (2, 77, 92, 54), 91, (27, 16), 'Reedy solo voice with quick rotor and echo.'),
    ('Pocket Organ', 'Stab', (1, 1, 1, 1), (0, 63, 0, 36), 104, (12, 14), 'Dry transistor chop for offbeat chords.'),
    ('Mod Club', 'Keys', (2, 1, 1, 1), (0, 66, 127, 35), 113, (0, 7), 'Direct, bright combo-organ registration.'),
    ('Garage Jab', 'Stab', (2, 2, 3, 4), (0, 72, 16, 45), 92, (30, 13), 'Short garage stab with a rotating echo.'),
    ('Reed Mist', 'Pad', (2, 1, 5, 2), (77, 95, 105, 89), 75, (9, 41), 'Dark combo swell with a slow rotor.'),
    ('Jazz Smoke', 'Keys', (3, 1, 4, 2), (8, 70, 121, 52), 85, (0, 21), 'Mellow trio organ with slow rotation.'),
    ('Blue Pedal', 'Bass', (3, 6, 2, 1), (0, 68, 86, 30), 78, (0, 8), 'Focused walking bass with prominent 16-foot pedal.'),
    ('Soul Rotor', 'Lead', (3, 2, 7, 7), (3, 84, 111, 54), 108, (16, 18), 'Fast spinning solo registration.'),
    ('Sunday Keys', 'Keys', (4, 3, 7, 6), (9, 76, 120, 53), 116, (0, 27), 'Open gospel drawbars with a strong rotor.'),
    ('Choir Rise', 'Pad', (4, 2, 5, 2), (88, 95, 116, 97), 92, (7, 49), 'Gospel registration voiced as a slow chord swell.'),
    ('Praise Chop', 'Stab', (4, 2, 4, 5), (1, 66, 25, 38), 106, (12, 22), 'Short, bright gospel chord.'),
    ('Deephouse', 'Bass', (5, 5, 1, 1), (0, 79, 28, 29), 106, (0, 6), 'Percussive organ bass with a heavy low register.'),
    ('Stage Stack', 'Keys', (5, 2, 8, 8), (2, 68, 126, 46), 123, (5, 19), 'Full rock registration through a fast rotor.'),
    ('Rock Ghost', 'Lead', (5, 1, 4, 4), (12, 77, 91, 64), 98, (32, 25), 'Rock-organ lead with a trailing echo.'),
    ('Velvet Wurl', 'Keys', (6, 2, 6, 3), (17, 84, 116, 64), 91, (0, 33), 'Rounded theater-organ chords with wide rotation.'),
    ('Pump Reed', 'Keys', (6, 3, 2, 2), (34, 84, 100, 58), 77, (0, 17), 'Reed harmonium with a little swell at the start.'),
    ('Picture Show', 'Lead', (6, 1, 7, 6), (8, 78, 112, 54), 100, (18, 32), 'Theater solo with a pronounced tremulant.'),
    ('Chapel Flute', 'Keys', (7, 1, 1, 1), (20, 70, 113, 67), 89, (0, 27), 'Stopped-pipe color without rotor.'),
    ('Octave Pipe', 'Lead', (7, 1, 3, 3), (28, 78, 98, 60), 115, (10, 33), 'Clear pipe solo with a swelling start.'),
    ('Soft Pedal', 'Bass', (7, 8, 1, 1), (13, 66, 119, 46), 79, (0, 18), 'Soft sustained pipe pedal.'),
    ('Cathedral', 'Pad', (8, 7, 1, 1), (82, 96, 127, 112), 111, (0, 58), 'Grand church swell with deep pedal and a long room.'),
    ('Vesper', 'Keys', (8, 2, 2, 1), (23, 78, 111, 78), 80, (0, 40), 'Darker church registration for held voicings.'),
    ('Vault Hit', 'Stab', (8, 3, 1, 1), (0, 79, 10, 79), 119, (0, 47), 'Short church hit with a long room tail.'),
)

TABLES = (
    ('Shapes', ('Soft Circuit', 'Square Pluck', 'Pulse Floor', 'Round Beacon', 'Pulse Horizon', 'Saw Steps')),
    ('Nasal', ('Reed Matrix', 'Buzz Pick', 'Hollow Drive', 'Pinched Solo', 'Reed Clouds', 'Resonant Run')),
    ('Grit', ('Pixel Keys', 'Broken Chip', 'Dirt Piston', 'Bit Razor', 'Dust Screen', 'Chip Ratchet')),
    ('Vocal', ('Vowel Keys', 'Talk Pluck', 'Mouth Bass', 'Formant Call', 'Choir Drift', 'Vowel Pulse')),
    ('Spiral', ('Spiral Keys', 'Copper Pick', 'Helix Sub', 'Twist Lead', 'Aurora Coil', 'Spiral Gate')),
    ('Fold', ('Fold Chords', 'Wire Pick', 'Fold Pressure', 'Fold Solo', 'Fold Haze', 'Folding Gate')),
    ('Octaves', ('Octave Felt', 'Octave Ping', 'Deep Octave', 'Octave Laser', 'Harmonic Veil', 'Octave Relay')),
    ('Glass', ('Crystal Keys', 'Glass Snap', 'Glass Driver', 'Crystalbeam', 'Glass Ocean', 'Prism Clock')),
    ('Chirp', ('Chirp Tines', 'Ping Grain', 'Chirp Piston', 'Radio Lead', 'Air Signals', 'Chirp Switch')),
)

# role, mode, base scan/bend/ripple, ADSR, cutoff/resonance, delay/room, description
VOICES = (
    ('Keys', 'poly', (32, 4, 5), (3, 94, 42, 68), (101, 5), (8, 21), 'Balanced keys with a short scan on each note.'),
    ('Pluck', 'poly', (20, 11, 7), (0, 74, 0, 53), (106, 6), (26, 18), 'Bright transient settles into the starting frame.'),
    ('Bass', 'mono', (26, 24, 4), (0, 76, 88, 33), (82, 16), (0, 5), 'Low mono voice with an opening filter.'),
    ('Lead', 'legato', (51, 17, 16), (7, 84, 107, 53), (103, 9), (18, 19), 'Sliding lead with a slow frame shift.'),
    ('Pad', 'poly', (22, 6, 8), (91, 106, 118, 95), (93, 5), (11, 45), 'Slow frame scan that blooms over the chord.'),
    ('Rhythmic', 'poly', (30, 14, 6), (10, 83, 109, 55), (100, 10), (23, 22), 'Tempo-synced scan animates held notes.'),
)


def amp(env):
    return dict(zip(('a', 'd', 's', 'r'), env, strict=True))


def recipes():
    for name, role, organ, env, cut, sends, note in ORGANS:
        mode = {'Lead': 'legato', 'Bass': 'mono'}.get(role, 'poly')
        knobs = dict(zip(('e1', 'e2', 'e3', 'e4'), organ, strict=True), **amp(env), cut=cut, vmode=mode,
                     porta=6 if role == 'Lead' else 0, oct=1 if role == 'Bass' else 2, send1=sends[0], send2=sends[1],
                     volume=100 if role == 'Bass' else 80, res=0, ftype='lp12')
        yield ('Bellows Organ Room', name, role, 'bellows', knobs, note)
    for table_id, (table, names) in enumerate(TABLES):
        for ix, ((role, mode, exc, env, eq, sends, note), name) in enumerate(zip(VOICES, names, strict=True)):
            scan, bend, ripple = exc
            cut, res = eq
            knobs = dict(e1=table_id, e2=scan + ((table_id * 13 + ix * 7) % 31) - 8,
                         e3=bend + ((table_id * 7 + ix * 3) % 18), e4=ripple + ((table_id * 5 + ix) % 12),
                         **amp(env), vmode=mode, ftype='lp24' if role == 'Bass' else 'lp12',
                         cut=cut + (table_id % 3) * 4 - table_id // 3 * 3, res=res,
                         fa=0, fd=65 + table_id, fs=0, fr=44, fenv=93 if role == 'Bass' else 64,
                         send1=sends[0], send2=sends[1], oct=1 if role == 'Bass' else 2,
                         porta=9 + table_id if role == 'Lead' else 0, volume=96 if role == 'Bass' else 84)
            if role in ('Keys', 'Pluck', 'Pad'):
                knobs.update(m1tgt=ME_TARGETS.index('E2') + 1, m1a=104 if role == 'Pad' else 0,
                             m1d=(107 if role == 'Pad' else 63 if role == 'Pluck' else 74) + table_id,
                             m1s=125 if role == 'Pad' else 9 if role == 'Keys' else 0, m1r=61,
                             m1amt=(100 if role == 'Keys' else 112) + table_id % 4, m1loop=0)
            elif role in ('Lead', 'Rhythmic'):
                knobs.update(ltype='wave', lspeed=(27 + table_id) if role == 'Lead' else 3 + table_id % 3,
                             lamt=88 if role == 'Lead' else 106, ldest='synth free' if role == 'Lead' else 'synth',
                             lx=0 if role == 'Lead' else 1, lx2=1 if role == 'Lead' else 1 + table_id % 3)
            yield ('Jacquard Atlas', name, role, 'jacquard', knobs, f'{table} table. {note}')


def export_presets(host):
    recipes_ = list(recipes())
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        commands = ['wait 300', f'webtables {folder / "wire.json"}']
        for i, (_, name, _, engine, knobs, _) in enumerate(recipes_):
            commands += [f'preset 2 {engine}', *(f'knob 2 {k} {v}' for k, v in knobs.items()),
                         f'trkname 2 {name.lower()[:11].replace(" ", "_")}', 'usersave 2 1', f'userdump 1 {folder / str(i)}']
        xy = folder / 'pack.xy'
        xy.write_text('\n'.join(commands) + '\n')
        subprocess.run([host, xy, folder], check=True, env={**os.environ, 'LOOM_LOAD': '0'})
        engines = json.loads((folder / 'wire.json').read_text())['lists']['engine']
        seen = set()
        for i, (collection, name, role, engine, knobs, note) in enumerate(recipes_):
            payload = (folder / str(i)).read_bytes()
            assert len(payload) == 97 and payload[:4] == b'\x15\0\0\0' and engines[payload[16]] == engine
            assert payload[16] == payload[17] and payload[18:22] == bytes(knobs[f'e{i}'] for i in range(1, 5)), name
            assert native.name_of(payload[4:]) == name.lower()[:11] and payload[16:] not in seen, name
            seen.add(payload[16:])
            yield dict(payload=base64.b64encode(payload).decode(), name=name, role=role, note=note, collection=collection)


# Separate waveform families: trajectories of partial amplitudes and phase, not 36 presets referencing the same waves.
# family, spectral form, (name, formant start/end, spectral slope, texture) per table.
WAVES = (
    ('01-Analog', 'analog', (('Pulse Drip', 2, 12, 1.10, .3), ('Saw Bloom', 1, 18, 1.05, .1), ('Hollow PWM', 4, 9, .86, .8),
                            ('Tri To Edge', 1, 11, 1.58, .35), ('Sync Bite', 2, 24, .84, .2), ('Slope Fold', 3, 15, 1.22, .55))),
    ('02-Formant', 'formant', (('Ah To Oo', 10, 3, 1.35, .3), ('Ee To Oh', 17, 5, 1.41, .5), ('Vox Sweep', 4, 19, 1.22, .4),
                              ('Talk Reed', 7, 15, 1.12, .30), ('Ghost Vox', 16, 10, 1.72, .7), ('Robot Mouth', 5, 24, 1.02, .23))),
    ('03-Metal', 'metal', (('Bronze Halo', 3, 21, 1.25, .4), ('Silver Bell', 6, 28, 1.46, .52), ('Steel Hypha', 9, 19, .9, .70),
                          ('Copper Dust', 12, 35, 1.76, .6), ('Tin Lagoon', 3, 14, 1.04, .8), ('Alloy Rings', 19, 6, .96, .43))),
    ('04-Bass', 'bass', (('Deep Comb', 2, 8, 1.24, .4), ('Sub Teeth', 1, 11, 1.35, .92), ('Rubber FM', 4, 18, 1.16, .65),
                        ('Bore Growl', 9, 5, 1.28, .78), ('Octave Dirt', 2, 15, .92, .61), ('Motor Vowel', 3, 12, 1.12, .9))),
    ('05-Air', 'air', (('Glass Tide', 16, 6, 1.49, .7), ('Ice Petals', 6, 27, 1.61, .38), ('Silk Cloud', 3, 17, 1.92, .54),
                      ('Pearl Drift', 9, 26, 1.45, .4), ('Air Organ', 2, 22, 1.61, .44), ('Blue Horizon', 21, 8, 1.34, .5))),
    ('06-Texture', 'texture', (('Radio Pollen', 6, 30, 1.26, .7), ('Digital Lace', 11, 21, 1.36, .86), ('Data Prism', 17, 8, 1.21, .56),
                              ('Circuit Rain', 4, 39, 1.02, .72), ('Fractal Buzz', 22, 14, .90, .8), ('Rust Signals', 15, 5, 1.12, .63))),
)
FRAMES, LENGTH = 16, 2048


def coefficient(kind, h, t, start, end, slope, texture):
    center = start + (end - start) * t
    bump = math.exp(-0.5 * ((h - center) / (1.1 + texture * 2.5)) ** 2)
    if kind == 'analog':
        width = .48 - (.36 - .10 * texture) * t
        pulse = math.sin(math.pi * h * width)
        shape = (1 - t) * pulse / h ** slope + t * (-1) ** h / h ** (slope - .2)
        return shape + .11 * bump, 0.0
    if kind == 'formant':
        top = math.exp(-0.5 * ((h - (center * 1.65 + 3)) / 2.7) ** 2)
        return (.34 + 4.8 * bump + (1.7 + texture) * top) / h ** slope, -.1 * h * t
    if kind == 'metal':
        sparse = 1 if h in (1, 2, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37) else .14
        return (.35 + 5.2 * bump) * sparse / h ** slope, texture * math.sin(h * 2.399) * (0.4 + t)
    if kind == 'bass':
        return (1 if h == 1 else (1.9 * bump + texture * t * (h % 3 == 1)) / h ** slope), texture * t * h / 7
    if kind == 'air':
        return (.80 + 2.8 * bump) * (.30 + .70 * math.cos(h * .31 + t * math.pi) ** 2) / h ** slope, .4 * math.sin(t * math.pi * 2 + h * texture)
    return (.25 + 4 * bump + texture * (1 + math.cos(h * 1.72 + t * 6))) / h ** slope, texture * math.sin(h * 4.39 + t * 5)


def riff(chunks):
    data = bytearray(b'WAVE')
    for tag, chunk in chunks:
        data.extend(tag + struct.pack('<I', len(chunk)) + chunk + b'\0' * (len(chunk) % 2))
    return b'RIFF' + struct.pack('<I', len(data)) + data


def export_wave_archive(destination):
    # A 48-harmonic basis stays below LOOM's 128-point cycle Nyquist limit; phases are continuous across frames.
    angles = [2 * math.pi * j / LENGTH for j in range(LENGTH)]
    sine = [[math.sin(h * x) for x in angles] for h in range(1, 49)]
    cosine = [[math.cos(h * x) for x in angles] for h in range(1, 49)]
    def write(z, name, data):
        z.writestr(zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(destination, 'w') as z:
        write(z, 'README.txt', 'Jacquard Wave Library • six families / 36 original tables\n\n'
              'Unzip, then import selected WAVs as wavetables on the LOOM samples page.\n'
              'The instrument offers at most 16 user tables, sharing the 32 sample-bank slots.\n'
              'Back up your bank first. Add files instead of replacing the bank.\n'
              'These are oscillator tables, not playable audio loops or Sketchbook presets.\n'
              'Each table is 16 phase-coherent 2048-point mono PCM frames.\n')
        for family, kind, entries in WAVES:
            for name, *recipe in entries:
                frames = []
                for n in range(FRAMES):
                    values = [0.0] * LENGTH
                    for h, (s, c) in enumerate(zip(sine, cosine, strict=True), 1):
                        a, p = coefficient(kind, h, n / (FRAMES - 1), *recipe)
                        sp, cp = a * math.sin(p), a * math.cos(p)
                        for j in range(LENGTH):
                            values[j] += cp*s[j] + sp*c[j]
                    frames.extend(values)
                scale = 29500/max(map(abs, frames))
                data = struct.pack(f'<{len(frames)}h', *(round(v * scale) for v in frames))
                fmt = struct.pack('<HHIIHH', 1, 1, 44100, 88200, 2, 16)
                write(z, f'{family}/{name}.wav', riff(((b'fmt ', fmt), (b'clm ', b'<!>2048 10000000 wavetable'), (b'data', data))))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', type=Path)
    parser.add_argument('--base', required=True, type=Path, help='Current cumulative v1 catalog')
    parser.add_argument('--revision', required=True, type=int)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    catalog = json.loads(args.base.read_text())
    if catalog['schema'] != 1 or args.revision <= catalog['revision']:
        parser.error('use the prior schema-1 catalog and a higher revision')
    args.output.mkdir(parents=True, exist_ok=True)
    rows = list(export_presets((args.host or native.host()).resolve()))
    for schema in (1, 2):
        presets = catalog['presets'] + [r for r in rows if schema == 2 or r['collection'] == 'Bellows Organ Room']
        (args.output / f'catalog-v{schema}.json').write_text(json.dumps(dict(schema=schema, revision=args.revision, presets=presets), indent=2) + '\n')
    export_wave_archive(args.output / 'jacquard-wave-library-1.zip')
    print(f'{len(ORGANS)} Bellows, {len(rows)-len(ORGANS)} Jacquard, {sum(len(f[2]) for f in WAVES)} WAV tables')


if __name__ == '__main__':
    main()
