# Kinema

Kinema is a native video editor for Apple silicon Macs. Cut picture and sound on a multitrack
timeline, compare both sides of a trim, grade the shot with [PrismColor](https://github.com/Braylindorf/PrismColor)
and queue an export while you keep editing.

**[Download Kinema 1.0.0](https://github.com/Braylindorf/Kinema/releases/tag/v1.0.0) · macOS 26 or later · [Apache 2.0](LICENSE)**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/color-dark.png">
  <img alt="Kinema’s Color workspace with the program monitor, video scopes and a multitrack timeline" src="docs/images/color-light.png">
</picture>

## Install

Download [Kinema-1.0.0-arm64.zip](https://github.com/Braylindorf/Kinema/releases/download/v1.0.0/Kinema-1.0.0-arm64.zip)
and its [SHA-256 checksum](https://github.com/Braylindorf/Kinema/releases/download/v1.0.0/Kinema-1.0.0-arm64.zip.sha256).
After verifying the archive, unzip it and drag Kinema into Applications. The app is **signed ad hoc**
and has no Apple notarization. macOS may block a downloaded copy.

## Build from source

Install Xcode 26 or later with Swift 6.2 or later and finish Xcode's first-launch setup.
From the folder containing `Package.swift`, run

```sh
scripts/bundle.sh release
open build/Kinema.app
```

Swift Package Manager resolves the pinned [PrismColor release](Package.resolved) on the first
build. Everything else uses Apple frameworks. No signing account or separate engine checkout is needed.

## Verify a download

Put the ZIP and its checksum in the same folder. From that folder, run

```sh
shasum -a 256 -c Kinema-1.0.0-arm64.zip.sha256
ditto -x -k Kinema-1.0.0-arm64.zip Kinema-1.0.0
codesign --verify --deep --strict Kinema-1.0.0/Kinema.app
```

These checks cover integrity. An ad hoc signature does not identify the publisher.
See the [release notes](CHANGELOG.md) before upgrading an existing project.

## Edit a sequence

1. Drop media into the project panel. Organize it in bins, search by name or create proxies
   for editing. Export reads the originals.
2. Set In and Out in the source monitor and insert or overwrite the shot. Use J, K and L to
   shuttle. Ripple, roll, slip and slide show both frames at the edit.
3. Drag an effect onto a clip, scrub its values or set keyframes in the inspector. Type titles
   in the program monitor. Drop transitions onto a cut or press ⌘D.
4. Use the Color workspace for curves, wheels, LUTs, keys, waveform, parade, vectorscope and
   histogram. The [color pipeline](docs/color.md) maps HDR inputs to a Rec. 709 SDR sequence.
5. Mix tracks with faders, pan, mute, solo, effects and meters. Save a Kinema project to keep
   the edit, keyframes and media references together.
6. Export the sequence or the marked range to H.264, HEVC including 10-bit, ProRes 422 or
   ProRes 4444. You can also export audio, save a still or exchange edits using Final Cut Pro 7
   XML and CMX 3600 EDL.

## Development

See the [development guide](CONTRIBUTING.md) for tests and release checks and
[Benchmarks](Benchmarks/README.md) for the reference sequences.

## Contributing and license

Created by **Braylin**.

Bug reports are welcome. **[Open an issue](https://github.com/Braylindorf/Kinema/issues/new?template=bug.yml)**
and include steps to reproduce the problem. For security problems, follow the
[security policy](SECURITY.md) instead.

Kinema is a solo project and doesn't accept pull requests, but you're free to fork it under
the [Apache License 2.0](LICENSE). Forks and copies must keep the copyright notice and the
[NOTICE](NOTICE) file, state what they changed, and not use the Kinema name or icon to suggest
endorsement.

[NOTICE](NOTICE) includes credits for PrismColor and the audio processing adapted from Spectra.
