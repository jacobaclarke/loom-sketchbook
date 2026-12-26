# LOOM Sketchbook

LOOM Sketchbook is an iPhone companion for [LOOM-8](https://github.com/charlesvestal/fm1-loom) on the FM-1. It backs up projects, presets, sequences and samples from the instrument; auditions LOOM sounds offline with LOOM's own DSP; records songs and CLIPS takes over USB; follows the instrument live; and can install FM-1 firmware from a feed you choose. It is in TestFlight beta.

- [User guide](ios/README.md) — every feature, the device tests, and the USB/Bluetooth transfer contract
- [Privacy policy](PRIVACY.md)
- [Licensing](LICENSING.md)

Requires iOS 18+ and an FM-1 running compatible standard LOOM-8 firmware (CLIPS features need [LOOM-8 CLIPS](https://github.com/jacobaclarke/fm1-loom/releases)).

## Repository layout

| Path | What |
|---|---|
| `ios/` | Swift package: `Sketchbook` (SwiftUI app), `SketchCore` (platform-independent logic, tested on Linux), `CLoomDSP` (C adapter plus a generated copy of LOOM's DSP) |
| `ios/Sources/CLoomDSP/Generated/` | Generated from `firmware/loom-8` by `ios/generate-audition-dsp.py`; don't edit by hand |
| `firmware/loom-8` | Git submodule: [jacobaclarke/fm1-loom](https://github.com/jacobaclarke/fm1-loom), branch `clips` (LOOM-8 plus CLIPS). The generated sources match the pinned commit. |

## Build from source

Clone with the firmware submodule:

```sh
git clone --recursive https://github.com/jacobaclarke/loom-sketchbook.git && cd loom-sketchbook
```

**Tests (Linux or macOS).** `SketchCore` and the DSP build with SwiftPM 6. Firmware-backed tests run against LOOM's host simulator and factory bank built from the submodule; without `LOOM_HOST` they skip.

```sh
mkdir -p ios/.build && (cd firmware/loom-8 && ./build.sh --host && python3 tools/gen_samples.py --factory-bank ../../ios/.build/factory.bin) && cd ios && export LOOM_HOST="$PWD/../firmware/loom-8/app/build/host/loom_host" LOOM_FACTORY_BANK="$PWD/.build/factory.bin" && swift test --scratch-path .build/native
```

**Check the generated DSP** against the submodule after updating it: `python3 ios/generate-audition-dsp.py --check` (regenerate without `--check`).

**iPhone app.** The SwiftUI target needs the iOS SDK. Either:

- **Linux, with [xtool](https://github.com/xtool-org/xtool):** from `ios/`, run `xtool dev build --configuration release --ipa`. The IPA has a linker signature only; compile `Assets.xcassets` and sign it with your own Apple developer identity and provisioning profile before installing. Or run `xtool dev` to build, sign and install with your own Apple account.
- **macOS, with Xcode:** open `ios/Package.swift` or use `xtool` as above.

Change the bundle ID in `ios/Info.plist` and `ios/xtool.yml` to one your team owns. Keep keys, profiles and signed builds out of Git.

## Firmware feeds

Builds from this repository have **no default firmware feed** and make no network requests until you choose one under **Settings and help → Firmware feed**:

- **Follow LOOM CLIPS Releases** — [jacobaclarke/fm1-loom releases](https://github.com/jacobaclarke/fm1-loom/releases): LOOM-8 plus CLIPS, built and attested by GitHub Actions.
- **Follow Upstream LOOM Releases** — [charlesvestal/fm1-loom releases](https://github.com/charlesvestal/fm1-loom/releases), without CLIPS.
- **Any GitHub repository** — paste its URL to follow its releases (each non-draft, non-prerelease release's single standard `.fwsc` and GitHub's SHA-256).
- **Any HTTPS folder** holding these files (a GitHub folder page such as `https://github.com/OWNER/REPO/tree/BRANCH/feed` is rewritten to `raw.githubusercontent.com`, because the updater never follows redirects):

| File | Contents |
|---|---|
| `latest.json` | the newest build: `schema` 1, `edition` `standard`, `sequence`, `identity` `FM-1_109NNNNN`, `version`, `sha256`, `size`, `published`, optional `notes` and `source` |
| `builds.json` | `{"schema": 1, "builds": [...]}`, older builds still downloadable |
| `<sha256>.fwsc` | each firmware image |

Clearing the field turns update checks off.

**Built-in default for your own builds.** To ship a build that starts with a feed, add the `LoomFirmwareFeed` key (an `https://` folder or releases URL) to the built app's `Info.plist` at build time — for example, from a gitignored `ios/Local.config` containing `LOOM_FIRMWARE_FEED=https://…/` read by your build script. Don't commit a private feed URL: a test checks that the tracked `ios/Info.plist` has none.

## Licence

LOOM Sketchbook is distributed under the **Mozilla Public License 2.0** (see [LICENSE](LICENSE)), matching LOOM-8's MPL-2.0 DSP. It contains no GPL code: LOOM-8's GPL-3.0-only acid engine, 909 models and 909 cymbal samples are left out (silent stand-ins in [ios/StandIns](ios/StandIns) take their place), so acid presets and 909 kit voices can't be previewed on the phone — they still play on the FM-1. A test fails if any file under `ios/Sources` carries a GPL licence identifier. See [LICENSING.md](LICENSING.md) and [NOTICE](NOTICE).

LOOM Sketchbook is not affiliated with teenage engineering or the FM-1's manufacturer.
