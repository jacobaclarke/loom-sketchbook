# Licensing

## The app: MPL-2.0, no GPL code

LOOM Sketchbook is distributed under the **Mozilla Public License 2.0** ([LICENSE](LICENSE)).

Why MPL-2.0:

- The app links a generated copy of LOOM-8's DSP (`ios/Sources/CLoomDSP/Generated/`), which is MPL-2.0 file by file. Using the same licence for Sketchbook's own code keeps the whole app under one licence that the bundled code already uses.
- LOOM-8's only GPL parts — the acid engine (`app/dsp/bass303.c`, `bass303.h`, GPL-3.0-only), the 909 kit models (`app/dsp/d909.c`, `d909.h`, GPL-3.0-only) and ER-99's 909 cymbal samples (GPL-3.0, built into the firmware's resource region) — are **not** in the app. `ios/generate-audition-dsp.py` copies silent MPL-2.0 stand-ins from [`ios/StandIns`](ios/StandIns) in their place; they declare only the interface `synth.c`, `drumline.c` and `Audition.c` call and contain no code of the engines. Acid presets and 909 kit voices therefore show as unavailable to preview on the phone (`LOOM_ABSENT`); they still play on the FM-1, whose firmware renders them.
- With no GPL code linked, nothing requires the app as a whole to be GPL, and MPL-2.0 (file-level copyleft) is compatible with distribution through TestFlight and the App Store as long as the MPL-covered source stays available — which this repository provides.
- Every remaining third-party source is under MPL-2.0 or a permissive licence (table below). `LicenceTests` (`ios/Tests/SketchCoreTests/LicenceTests.swift`) fails if any file under `ios/Sources` carries a GPL, LGPL or AGPL `SPDX-License-Identifier` or a GPL marker on its first line.

Comments in `synth.h`, `synth.c` and `drumline.*` still describe the GPL engines the firmware uses; they are documentation in MPL-2.0 files, not GPL code.

## File by file

| Files | Licence |
|---|---|
| Files carrying an `SPDX-License-Identifier` line | the licence it names |
| `ios/Sources/CLoomDSP/Generated/**` without SPDX (generated tables, `presets.h`, `samples.h`, `wavetables.h`, …) | as their LOOM-8 source (MPL-2.0); sampled material as credited in `ios/Sources/CLoomDSP/Generated/NOTICE` |
| `ios/StandIns/*` (copied to `Generated/dsp/bass303.*`, `d909.*`, `cymbals.h`) | MPL-2.0 |
| Everything else in this repository (Sketchbook's own Swift, C, Python, assets and docs) | MPL-2.0 ([LICENSE](LICENSE)), Copyright (C) 2026 Jacob Clarke |
| `firmware/loom-8` (submodule, build-time input only, not shipped in the app) | its own `LICENSING.md` (includes GPL-3.0-only files the generator skips) |

The MIT, BSD and other notices for code LOOM-8 ports and the credits for sampled material are reproduced in [`ios/Sources/CLoomDSP/Generated/NOTICE`](ios/Sources/CLoomDSP/Generated/NOTICE), which the generator writes from LOOM-8 and which the app should show in its notices. That file reproduces LOOM-8's licensing in full, so it also describes the GPL parts the app leaves out.

## Third-party code and material in the app

| Component | Where | Origin | Licence |
|---|---|---|---|
| LOOM-8 DSP, sequencer, presets | `Generated/dsp`, `Generated/seq` | Charles Vestal, [fm1-loom](https://github.com/charlesvestal/fm1-loom) (CLIPS fork: [jacobaclarke/fm1-loom](https://github.com/jacobaclarke/fm1-loom)) | MPL-2.0 |
| `fastmath.h` | `Generated/dsp` | [fm1-base](https://github.com/charlesvestal/fm1-base) | MPL-2.0 |
| Plate reverb, delay slew | `efx.c` | after [schwung-9W9](https://github.com/athousanddetails/schwung-9W9), relicensed into LOOM-8 by its author | MPL-2.0 (with permission) |
| 909 kick/snare/clap sample renders | `samples.h` | rendered by LOOM-8 (see NOTICE) | as listed in NOTICE |
| Braids engines | `braids.h` | Mutable Instruments Braids, Emilie Gillet | MIT |
| knit unison, tartan, PSX reverb | `synth.c`, `psxrev.h` | NuSaw, Chordism, schwung-psxverb (Charles Vestal) | MIT |
| x drum models | `drumline.c` | MACHINEDRUM, Branislav Đalić | MIT |
| sophie / digisophie | `drumline.c`, `digisophie.*` | Matt Estela and contributors | MIT |
| Gate patterns | `efx.c` | Open-XY Trance Gate | MIT |
| "rat" insert effect | `efx.c` | LOOM-8's own model of the RAT pedal (not dm-Rat code) | MPL-2.0 |
| Factory samples | `samples.h` | VSCO 2 CE, u/FCTRYBEATS breaks, University of Iowa MIS — see NOTICE | as listed in NOTICE |
| zlib | system library (`CZlib` module map only) | zlib | not bundled |

### Left out (GPL)

| Component | Origin | Licence |
|---|---|---|
| Acid engine (TB-303), `bass303.*` | X0X / schwung-303, from Open303 (MIT), [jc303](https://github.com/midilab/jc303) (GPL-3.0), [dm-Rat](https://github.com/davemollen/dm-Rat) (GPL-3.0), Optimist (GPL-3.0-only) | GPL-3.0-only |
| 909 kit models, `d909.*` | schwung-9W9 by athousanddetails, from [ER-99](https://github.com/matthewcieplak/er-99) | GPL-3.0-only |
| 909 cymbal samples, `cymbals.h` | ER-99 by Matthew Cieplak, via 9W9 | GPL-3.0 |

LOOM-8's Bluetooth stack (Optimist, taken under MPL-2.0), micro-ecc (BSD-2-Clause), AOSP SBC (Apache-2.0) and JieLi tables are firmware-only and not compiled into the app.
