# Android captures

All displayed speech is a generated synthetic fixture. No user speech, real pairing credential or personal text is included.

**This folder holds only the captures a doc or the website needs**, not a gallery of every render. Screenshots taken while
working on a change are evidence for the pull request, not repo content: do not commit them (see [AGENTS.md](../../../AGENTS.md)).
`docs/screenshots/` is gitignored, so a new file here needs `git add -f`, and `scripts/check-doc-images.py` fails when a
tracked image is not embedded by a doc, read by the site build or read by a test.

What is kept, and who needs it:

- `notes-library-cover-populated-*`, `floating-listening-cover-*`, `keyboard-listening-*`: the repository README's hero row.
- `notes-library-*`, `history-list-inner-light`, `scratchpad-*`, `learned-list-*`, `emulator-notes-kept-audio-playing`:
  embedded in [android/README.md](../../../android/README.md).
- `keepkb-*`, `keyboard-final-*`, `keyboard-look-gboard-listening-*`, `notes-retranscribe-consent-*`, `onboarding-pair-*`,
  `quick-dictate-*`, `share-to-notes-dialog-*`, `scratchpad-*`: sources of the website's responsive WebP copies
  (`site/prepare_images.py`, see [site/README.md](../../../site/README.md)).
- `emulator-cleanup-streaming.mp4` and the `*-gfxinfo.txt` / `emulator-notes-result.txt` files: the measurements quoted in
  [android/README.md](../../../android/README.md) (not screenshots; tiny).

## Where renders go now

| Source | Output |
| --- | --- |
| Robolectric renders (`./gradlew testDebugUnitTest`, every `*RenderTest`, `NotesSpeakersTest` and so on) | `android/app/build/screenshots/` (gitignored `build/`) |
| Emulator checks (`android/scripts/e2e-all.sh`, `emulator-*.py`) | `$CHIRP_E2E_OUTPUT`: `/tmp/chirp-android-e2e.*` for the sweep, `build/screenshots/android-emulator/` for a bare `emulator-check.py` or `emulator-smoke.py` |

To show a change in a PR, attach the relevant renders with `gh pr comment <N> --attach file.png#alt` (synthetic data only: attachments on
this public repo are public) and do not `git add` them. To put a capture in a doc or on the site, embed it from that doc in the same PR and
`git add -f` only that file. Renders are not pixel-stable across runs (ripple, anti-aliasing), so refresh a kept file only
when the change really alters it.

The earlier per-surface inventory of every committed render (hundreds of PNGs, with their capture notes and validation
history) lives in git history: `git show 4993555e:docs/screenshots/android/README.md`.
