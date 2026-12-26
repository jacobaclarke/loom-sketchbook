# Licensing

## The app as a whole: GPL-3.0-only

LOOM Sketchbook links a generated copy of LOOM-8's DSP (`ios/Sources/CLoomDSP/Generated/`). Most of it is MPL-2.0, but the acid engine (`dsp/bass303.c`, `bass303.h`) and the 909 models (`dsp/d909.c`, `d909.h`) are **GPL-3.0-only**, and `dsp/cymbals.h` embeds ER-99's 909 cymbal samples (GPL-3.0). A binary that includes them is therefore distributed under **GPL-3.0-only** ([LICENSE](LICENSE)), and its complete corresponding source must be available under it. The MPL-2.0 files may be combined with GPL-3.0 code (MPL-2.0 §3.3; none is marked "Incompatible With Secondary Licenses").

## File by file

| Files | Licence |
|---|---|
| Files carrying an `SPDX-License-Identifier` line | the licence it names |
| `ios/Sources/CLoomDSP/Generated/**` without SPDX (generated tables, `presets.h`, `samples.h`, `wavetables.h`, …) | as their LOOM-8 source; see `ios/Sources/CLoomDSP/Generated/NOTICE` |
| `ios/Sources/CLoomDSP/Generated/dsp/bass303.*`, `d909.*`, `cymbals.h` | GPL-3.0-only (`LICENSES/GPL-3.0-only.txt`) |
| Everything else in this repository (Sketchbook's own Swift, C, Python, assets and docs) | GPL-3.0-only (`LICENSE`), Copyright (C) 2026 Jacob Clarke |
| `firmware/loom-8` (submodule) | its own `LICENSING.md` |

Full texts: [GPL-3.0-only](LICENSES/GPL-3.0-only.txt), [MPL-2.0](LICENSES/MPL-2.0.txt). The MIT, BSD-2-Clause and other notices for code LOOM-8 ports (Braids, NuSaw, Chordism, psxverb, MACHINEDRUM, Sophie/digisophie, Open-XY's gate) and the credits for sampled material are reproduced in [`ios/Sources/CLoomDSP/Generated/NOTICE`](ios/Sources/CLoomDSP/Generated/NOTICE), which the generator copies from LOOM-8 and which the app should show in its notices.

## Third-party code and material in the app

| Component | Where | Origin | Licence |
|---|---|---|---|
| LOOM-8 DSP, sequencer, presets | `Generated/dsp`, `Generated/seq` | Charles Vestal, [fm1-loom](https://github.com/charlesvestal/fm1-loom) (CLIPS fork: [jacobaclarke/fm1-loom](https://github.com/jacobaclarke/fm1-loom)) | MPL-2.0 |
| `fastmath.h` | `Generated/dsp` | [fm1-base](https://github.com/charlesvestal/fm1-base) | MPL-2.0 |
| Acid engine (TB-303) | `bass303.*` | X0X / [schwung-303](https://github.com/charlesvestal/schwung-303), from [Open303](https://github.com/RobinSchmidt/Open303) (MIT), [jc303](https://github.com/midilab/jc303) (GPL-3.0), [dm-Rat](https://github.com/davemollen/dm-Rat) (GPL-3.0), [Optimist](https://github.com/w0ts/optimist) (GPL-3.0-only) | GPL-3.0-only |
| 909 kit models | `d909.*` | [schwung-9W9](https://github.com/athousanddetails/schwung-9W9) by athousanddetails, from [ER-99](https://github.com/matthewcieplak/er-99) | GPL-3.0-only |
| 909 cymbal samples | `cymbals.h` | ER-99 by Matthew Cieplak, via 9W9 | GPL-3.0 |
| Plate reverb, 909 kick/snare/clap renders | `efx.c`, `samples.h` | 9W9, relicensed into LOOM-8 by its author with credit | MPL-2.0 (with permission) |
| Braids engines | `braids.h` | Mutable Instruments Braids, Emilie Gillet | MIT |
| knit unison, tartan, PSX reverb | `synth.c`, `psxrev.h` | NuSaw, Chordism, schwung-psxverb (Charles Vestal) | MIT |
| x drum models | `drumline.c` | MACHINEDRUM, Branislav Đalić | MIT |
| sophie / digisophie | `drumline.c`, `digisophie.*` | Matt Estela and contributors | MIT |
| Gate patterns | `efx.c` | Open-XY Trance Gate | MIT |
| Factory samples | `samples.h` | VSCO 2 CE, u/FCTRYBEATS breaks, University of Iowa MIS — see NOTICE | as listed in NOTICE |
| zlib | system library (`CZlib` module map only) | zlib | not bundled |

LOOM-8's Bluetooth stack, micro-ecc (BSD-2-Clause), AOSP SBC (Apache-2.0) and JieLi tables are firmware-only and not compiled into the app; their notices appear in NOTICE because it reproduces LOOM-8's licensing in full.

## App Store and TestFlight

GPL-3.0 and Apple's App Store/TestFlight terms are widely regarded as conflicting (additional usage restrictions, no relicensing). Builds distributed through Apple therefore need a decision by the copyright holders; this repository does not resolve it.
