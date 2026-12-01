# iPhone and iPad screenshots

All displayed speech is a generated synthetic fixture. No user speech, real pairing credential or personal text is included.

**This folder holds only the captures a doc or the website needs**, not a gallery of every state. Screenshots taken while
working on a change are evidence for the pull request, not repo content: do not commit them (see [AGENTS.md](../../../AGENTS.md)).
`docs/screenshots/` is gitignored, so a new file here needs `git add -f`, and `scripts/check-doc-images.py` fails when a
tracked image is not embedded by a doc, read by the site build or read by a test.

Naming: `iphone-…` and `ipad-…` are the device; a `-dark` suffix (or `iphone-dark-…` / `ipad-dark-…` prefix) is the dark
appearance and a bare name is light; `-ax5` is the largest accessibility text size. The website's copies are derived from the
site-used files here by `site/prepare_images.py`. The kept files are embedded by [ios/README.md](../../../ios/README.md) or
named by `site/pages/`.

## Capturing

UI runs attach every screenshot to the `.xcresult` (`keepAlways`); nothing writes into the repository. `ios/scripts/e2e-all.sh`
exports them to `$CHIRP_E2E_OUT/<device>-attachments/` (default `/tmp/chirp-ios-e2e-all.*`). Attach the ones a reviewer
should see to the PR with `gh pr comment <N> --attach file.png#alt` (public repo: synthetic data only). Embed one in a doc only when the doc needs it, then `git add -f` that file.

The shell and Settings captures come from `TEST_RUNNER_CHIRP_SCREENSHOTS=1` UI runs on iPhone and iPad simulators:
`ChirpScreenshotUITests/testCaptureShell`, `ChirpSettingsUITests/testCaptureSettingsTour`,
`ChirpKeyboardUITests/testKeyboardStateScreenshotsInMessages` (with `TEST_RUNNER_CHIRP_PREVIEW_FILE`), and the screenshot cases
in `ChirpNotesUITests`. Fix the status bar with `xcrun simctl status_bar UDID override --time 09:41`. Export attachments with
`xcrun xcresulttool export attachments`.

- **Dark:** set the device's appearance before the run, and pass `TEST_RUNNER_CHIRP_NOTES_APPEARANCE=dark` so the Notes cases don't switch appearance mid-test. If live switching doesn't take, set `UserInterfaceStyleMode` (2 is dark) in the device's `com.apple.uikitservices.userInterfaceStyleMode.plist` while it is shut down, then boot it. Check that dark captures really are dark.
- **Landscape** (the iPad sidebar and Notes captures, `*-keyboard-landscape-*`, `iphone-landscape-*`): XCUIScreen returns these in portrait bounds with the top of the screen on the right. Rotate them 90° counter-clockwise before using them.
- **Keyboard / Android strip comparison:** `uv run --with pillow python ios/scripts/strip-compare.py` builds `strip-compare-*.png` under `build/screenshots/ios/` from iOS keyboard captures and Android renders you point it at (`--ios`, `--android`, `--out`). They are review material: attach them to the PR.

The earlier per-surface inventory of every committed capture lives in git history:
`git show 4993555e:docs/screenshots/ios/README.md`.
