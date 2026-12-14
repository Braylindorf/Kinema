# Working on Kinema

Use an Apple silicon Mac with macOS 26 or later and Xcode 26 or later. Swift 6 language
mode and strict concurrency are enabled. The app depends on Apple frameworks and the
first-party [PrismColor package](docs/color.md).

## Test a change

The local test commands and benchmark script use `timeout`. If `command -v timeout`
finds nothing, put the GNU Coreutils version on your PATH. GitHub Actions enforces
the test timeout directly. Building and running the editor requires neither tool.

```sh
swift build --disable-automatic-resolution -j 3
timeout 300 swift test --disable-automatic-resolution -j 3
```

For a focused run, append `--filter KinemaRenderTests` or another suite name to the test
command. Metal shaders compile at runtime. The GitHub workflow builds all tests, runs the
model and audio suites and verifies the archives. Run the complete suite on a physical
Apple silicon Mac to check Metal, hardware codecs and playback.

Use generated fixtures in temporary directories. Keep the audio device closed in tests
and avoid camera, microphone and screen capture permission prompts.

## Check the app

Build a copy with its own identifier for all diagnostic launches. Each diagnostic quits
when finished. The self-test uses real menus, mouse events and a visible window, so run it
only on an idle desktop. It stays silent. A covered window can cause skipped checks.

```sh
KINEMA_BUNDLE_ID=com.bsuite.kinema.dev scripts/bundle.sh release
app=build/Kinema.app/Contents/MacOS/Kinema
checks=$(mktemp -d)
KINEMA_SNAPSHOT="$checks/screens" timeout 180 "$app"
KINEMA_SELFTEST="$checks/self" timeout 180 "$app"
```

Inspect the captures, `snapshot.log`, `selftest.log` and `measurements.txt`. Review any
skips. Measure with [the reference benchmarks](Benchmarks/README.md) on a quiet Mac using
AC power. Report the chip, build, timings, drops and missed budgets with a performance change.

## Project structure

- KinemaCore owns the value model, exact time, saved IDs and edits. Keep project and effect
  IDs stable. Make a gesture one undo operation.
- KinemaMedia, KinemaRender and KinemaAudio share types through Core. KinemaEngine coordinates
  playback and export. KinemaUI and KinemaApp host the editor.
- Keep frame data on IOSurfaces. Keep disk and decoding work off the main thread. The audio
  render callback must never allocate, lock or wait.
- Include a focused regression test for a fix. Describe the observed behavior, how to reproduce
  it, what changed and how it was checked. See [Security](SECURITY.md) for sensitive reports.

## Prepare a local release

Check the version and build number in `Resources/Info.plist`, the lockfile, release notes,
licenses and notices. From a reviewed checkout with `KINEMA_BUNDLE_ID` unset, run

```sh
scripts/release.sh
(cd build && shasum -a 256 -c Kinema-1.0.0-{arm64,source}.zip.sha256)
```

The script builds the arm64 app, saves symbols separately, strips the binary, signs ad hoc,
checks the bundle before and after extraction, and writes app and source ZIPs with SHA-256
sidecars under `build/`. Keep the dSYM locally. The source package includes the public
files listed in `scripts/source-release.py` plus Swift sources and tests. Review the file
list, extract the source ZIP into an empty directory and rerun the build and tests there.
The scripts make no Git changes and upload nothing.
