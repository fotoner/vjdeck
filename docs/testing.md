# Testing

In a pull request, run only the tests that cover what the change affects and the
tests it adds. The full suite runs right before a release, and a failure is fixed
before the release goes out. See [Tests](../CONTRIBUTING.md#tests).

To run single test classes, add `-only-testing:VJDeckTests/<class>` (once per
class) to a `test` command below.

For the full suite, start in a clean checkout on Apple Silicon with the requirements in
[README.md](../README.md#빌드). Run from the repository root:

```bash
./scripts/bootstrap.sh
./scripts/bootstrap.sh --verify-only
python3 Tests/Scripts/release-tests.py
Tests/Scripts/update-psl-tests.sh
xcodegen generate
xcodebuild -project VJDeck.xcodeproj -scheme VJDeck -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/.build/DerivedData" \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
xcodebuild -project VJDeck.xcodeproj -scheme VJDeck -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/.build/DerivedData" \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
xcodebuild -project VJDeck.xcodeproj -scheme VJDeck -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/.build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO build
```

CI does the same preparation and builds, but on a push or a pull request it only
builds the tests. To run the full suite there as well, start the workflow by hand on
a branch of vjdeck/app:

```bash
gh workflow run clean-build.yml -R vjdeck/app --ref main
```

Use a separate `-derivedDataPath` for concurrent runs and a fresh
`-resultBundlePath` if you need a saved test result. The full suite runs in both Debug and Release; the
Release build also checks the app target. See
[the regression matrix](../Tests/REGRESSION_MATRIX.md) for playback and sync
coverage. FFmpeg and dav1d are built, and their source pins tested, in
[vjdeck/ffmpeg](https://github.com/vjdeck/ffmpeg).

`AppUpdaterTests` uses isolated signed fixtures to cover download validation,
install location restrictions, helper setup failures with a live parent,
ownership handoff, and forced termination before and after the atomic bundle
exchange. Cleanup checks preserve live downloads and orphaned child processes,
then remove abandoned downloads and staging without touching the installed app.
`AppUpdaterComponentTests` builds signed apps with a symlinked framework and a
helper tool (standing in for CEF and Deno) to cover reusing identical installed
parts without their quarantine, downloading changed, missing, or modified
parts, rejecting parts from another build, and falling back to the full zip.
`AppUpdaterChannelTests` covers which release each channel picks, the forced Beta
channel of a beta build, and what a settings change does to a check or download.
Release script tests use temporary git repositories
and mocked build/GitHub commands; they never publish an actual release.

For the connected software sync checks, run `-only-testing:VJDeckTests/SyncPipelineIntegrationTests`
with either configuration and a fresh result bundle. These tests prepare seeded
PCM reference audio, feed complete host-timestamped query windows through a fake
microphone capture boundary, and observe the real orchestrator, Shazam custom
catalog, local refiner, and sync view model. They use a controlled playback clock
and callback sink and do not request microphone permission or open an audio device.

The test target compiles `PlaylistStore` with `VJDECK_TESTING`, so its default
playlist library URL is stable within a test process and lives in a unique
temporary directory. Explicit-URL persistence tests use their own temporary
destinations. The application target retains its Application Support URL.

For changes involving playback or hardware, also run the app in Xcode and
exercise the affected path with real media. Microphone sync, MIDI controllers,
and Syphon receivers require their respective devices or applications and
cannot be established by the automated suite alone.
