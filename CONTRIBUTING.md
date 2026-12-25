# Contributing to VJDeck

Use an Apple Silicon Mac with Xcode 27.3 or later (on a macOS it supports) and
XcodeGen 2.40 or later; the built app runs on macOS 15.4 or later. Follow the
bootstrap, generation, Debug and Release test, and Release app build commands in
[docs/testing.md](docs/testing.md). The first bootstrap downloads the pinned
FFmpeg build from [vjdeck/ffmpeg](https://github.com/vjdeck/ffmpeg) releases into
ignored `.ffmpeg/`, and pinned yt-dlp and Deno binaries and their licenses into
ignored `.web-tools/`. The Syphon binaries are tracked in `Frameworks/`.

In a pull request, run only the tests the change affects and the ones it adds;
the full test suite runs right before a release. See [Tests](#tests). If you edit
`project.yml`, run `xcodegen generate` and include the generated
`VJDeck.xcodeproj` changes in the same commit. Do not commit `.ffmpeg/`,
`.web-tools/`, `.build/`, or other local build products.

When changing a bundled dependency, update its version, source provenance,
license notice, and verification value together. The FFmpeg and
dav1d notices are documented in [Notices/README.md](Notices/README.md); the
FFmpeg release tag and SHA-256 values live in `scripts/fetch-ffmpeg.sh`, and the
web helper versions and SHA-256 values in `scripts/fetch-web-tools.sh`.
Measure hashes from the actual artifacts before updating them. To change FFmpeg
or dav1d, build and publish a new release in
[vjdeck/ffmpeg](https://github.com/vjdeck/ffmpeg) (see its README), then update
`scripts/fetch-ffmpeg.sh`.

For the step-by-step Korean release procedure and failure recovery commands,
see [the release guide](docs/release-guide.ko.md).

To publish a release, add a `## [VERSION]` section to `CHANGELOG.md`, merge it,
run the full test suite (see [Tests](#tests)), and run `scripts/release.sh patch|minor|major|VERSION` from a clean `main` that
matches `origin/main` (`--dry-run` previews it). The script bumps
`Resources/Info.plist`, builds and ad-hoc signs the Release app, pushes the
`Bump version to vVERSION` commit and tag, and uploads `VJDeck.dmg`,
`VJDeck-VERSION.zip`, `VJDeck-VERSION-slim.zip`, and
`VJDeck-VERSION-components.json`, plus the separate x86_64 Intel app
(`VJDeck-Intel.dmg`, `VJDeck-VERSION-x86_64.zip`), to the public
[vjdeck/app releases](https://github.com/vjdeck/app/releases) with that
changelog section as notes. Update parts are not attached to the app release:
a new Chromium Embedded Framework build goes once to its own `cef-<hash>`
release in the public [vjdeck/cef](https://github.com/vjdeck/cef) repository
(not marked Latest, so the CEF engine build keeps that), and Deno downloads
from Deno's own release, so the app keeps Deno Land's signature on it. Never
delete the `cef-<hash>` releases in vjdeck/cef; older manifests point at them.
It needs `gh auth login` with write access to vjdeck/app and vjdeck/cef.
Missing or empty release notes and missing repository write access stop the
script before the version changes. If publishing fails after committing, the
script prints commands to finish the release using the existing commit, tag,
and assets. Both release commands use `scripts/build-dmg.sh` for building,
signing, and packaging; `--app PATH --output PATH` packages an existing app.

Release builds check `vjdeck/app` on launch. Writable copies directly in
`/Applications` or `~/Applications` download and verify the new version, and
install it when VJDeck quits or from Settings →
General → Restart to Update, after a confirmation that playback will stop.
Other locations, missing zip assets, and failed automatic updates show a manual
download link in Settings. Development Release builds are never replaced.
With Settings → General → Automatic Updates off, a new version is only offered as
that manual download. The Stable channel takes GitHub's latest release; the Beta
channel takes the highest version among all releases, prereleases included, and
skips a beta without a zip for that kind of Mac. A build whose version has a
suffix (`1.11.0-b4`) is a beta build and always on the Beta channel. In an
Applications folder it also saves that channel, so switching back to Stable is
up to the user once a stable version is installed.
Betas order as `1.11.0-b4` < `1.11.0-b10` < `1.11.0`.
When a release lists its parts in `VJDeck-VERSION-components.json`, the update
downloads the slim zip, which leaves out the Chromium Embedded Framework and
Deno, and copies each part from the installed app when its code directory hash
(CDHash) matches. Only changed parts are downloaded, from the URL in the
manifest (github.com/vjdeck/ or Deno's releases only). If that fails, the
update downloads the full `VJDeck-VERSION.zip`, which older copies always use.
Downloads have separate work directories in `~/Library/Caches/com.bada.VJDeck/Updates`.
Each download records its owning app, subprocess, and installer. On launch,
VJDeck removes abandoned marked downloads and staging directories for that
installed copy, preserving live processes and their remaining child processes.
The installer copies onto the destination volume, rechecks the signature and
metadata, and uses the bundled `VJDeckUpdateSwap` tool to exchange complete
bundles atomically. A failed install leaves the existing app in place and records
the version plus a `failed-version.log` diagnostic in that cache directory;
that version is offered for manual installation instead of downloading again.
Even when helper setup fails, relaunch waits for the old app to exit first.
Keep that asset name and the bundle ID unchanged,
or installed copies ignore the release. Debug builds skip the check unless
launched with `-forceUpdateCheck YES`; that flag still respects install locations.
Ad-hoc signature verification detects damage but does not authenticate the
publisher. Update authenticity continues to rely on control of vjdeck/app (and of vjdeck/site for copies up to 1.8.0);
separate signed update metadata is not part of this implementation.

Copies up to 1.8.0 still query `ImBada/VJDeck-site`, which GitHub redirects
to `vjdeck/site` because the repository was transferred. Releases up to 1.9.0
were mirrored there, and its latest release (v1.9.0) moves those copies to a
version that checks `vjdeck/app`; later releases are published only to
`vjdeck/app`. Never delete that v1.9.0 release or create a repository at the
old path, or those copies stop receiving updates.

## Tests

In a pull request:

- Run only the tests that cover what the change affects and the tests it adds,
  with `-only-testing:VJDeckTests/<class>`. Do not run the full test suite.
- If the code changes afterwards, in a review fix for example, run the tests for
  that change again before the merge.
- Every pull request body has the test checklist from the
  [pull request template](.github/PULL_REQUEST_TEMPLATE.md). GitHub fills it in on
  the web; with `gh pr create --body`, copy it in. Check the box only after the
  run, with the classes and the result. Do not merge while it is unchecked.

Before a release, betas included:

- Run the full test suite right before publishing, on the commit that will be
  released, with the commands in [docs/testing.md](docs/testing.md).
- If it fails, do not release. Fix it in a pull request, then run the full suite
  again on the new commit, and release once it passes.

CI does not run the tests on a push or a pull request: it builds the app and the
tests and runs the release script checks. Started by hand, it runs the full suite
too (see [docs/testing.md](docs/testing.md)); that does not replace the run before a
release.

## Beta features

A feature that is not final yet is a case of `BetaFeature` (`Sources/Utilities/BetaFeature.swift`). It is
there in beta builds, whose version has a suffix (`2.1.0-b1`), and in Debug builds. A stable build has no
menu item, button or shortcut for it and does not bring it back at launch or with a layout.

- **A tool window**: pass `beta:` to its entry in `ToolWindow.all`. The menus, launch and layouts follow.
- **Anything else**: check `BetaFeature.<case>.isEnabled` wherever it shows, opens or is restored.
- Say in README.md that only beta versions have it, and leave it out of the notes of a stable release.
- To make it final, remove the case, what no longer compiles, and the line in README.md.

## Layouts

A layout (the Layout menu) keeps everything as it is set up, and loading one replaces all of it: the
windows, every input mapping, Master Output and the layers, the effects and their presets, the cue lists,
the Dashboard's profiles, the Timecode, the BPM Clock, what is set on each deck, and the Settings window.

**Check this in every change.** Whatever a change adds that a user can set and that lasts (a setting, a
window, an effect chain's field, a list, a value in `UserDefaults` or in a file of its own) goes into the
layouts in the same pull request:

- **A window**: `WindowLayout`. A tool window is an entry in `ToolWindow.all`.
- **An input mapping**: nothing to do for a store in `MIDIMappingStore.shared`.
- **A setting in `AppSettings`**: `LayoutSetting.all`. `LayoutStateTests` fails while one is neither there nor
  in `LayoutSetting.leftOut`.
- **Anything else**: a field in `LayoutState`, with `layoutState` and `restore(_:)` on the model that has it,
  called from `WindowLayouts.currentState()` (it does not compile without the field) and
  `WindowLayouts.apply(_:)`, which no test covers: check it in the app. A field added to a type that
  is saved whole (`FXChain`, `MasterLayerStack`, `CueList`, `DashboardControl`) comes along by itself.
- A new field is optional. Layouts from before it do not have it, and loading one then leaves that part of
  the app as it is.
- Add a test that saves it, changes it and restores it, and name it in the texts of the Layout menu's alerts
  and in README.md if users would look for it there.

A layout leaves out, on purpose:

- what is played: the videos on the decks and their positions, routed tabs and Syphon inputs, whether
  the Timecode runs and where it is, Auto Sync, and which display Master Output fills;
- libraries that every layout shares: playlists, FastFind's folder and search options, hot cues and beat
  grids of files, and the Web Browser's tabs, bookmarks, history and settings;
- what belongs to this Mac: cache and memory limits, updates, and which hints were shown.

If something new belongs on this list rather than in the layouts, add it here with the change.

## Implementation principles

- VoiceOver and other assistive technologies are out of scope. Do not add
  accessibility roles, labels, actions, or keyboard activation for them, and do
  not treat missing support as a bug or a regression in reviews.
- A border on a button means it can be mapped to MIDI, OSC or keys. Mappable
  buttons are bordered (`MappableControlButton`);
  buttons that can't be mapped are borderless toolbar buttons
  (`ToolbarControlButton`, SwiftUI `WebBrowserToolbarButton`), wherever they
  sit. Over video, an unmappable button may keep a dark backing for contrast,
  but still no border (the deck's audio output button). Neighboring toolbar
  buttons are `ToolbarButtonLook.spacing` (2pt) apart.
  Segmented switches such as the Layers OFF|ON switch are not buttons and keep
  their own look.
- Input mapping (🔗) is the last button of its row in every window. Use
  `InputMappingButton` (SwiftUI `InputMappingToolbarButton`) for it rather than
  building one from a toolbar button. The Dual Deck window is the exception: its
  one button maps both decks and the crossfader.
