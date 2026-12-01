# Agent guidelines

## Screenshots are PR evidence, not repo content

Do not commit screenshots, screen recordings or UI renders. The repository once carried about 1,500 of them (170 MB of
tracked images) and every clone pays for that.

- **Generate into an ignored place.** Robolectric renders land in `android/app/build/screenshots/`, `mac/scripts/snapshots.sh`
  writes `build/screenshots/mac/`, emulator scripts use `$CHIRP_E2E_OUTPUT` (default `/tmp/chirp-android-e2e.*` or
  `build/screenshots/android-emulator/`), and iOS UI runs keep theirs in the `.xcresult`
  (`$CHIRP_E2E_OUT` for `ios/scripts/e2e-all.sh`). Never point a tool at `docs/`, and never `git add` a render.
- **Show it in the PR instead.** `scripts/pr-evidence.sh --pr <N> FILE...` pushes the images to a secret gist and posts them
  inline as a PR comment (or prints the Markdown for the PR description). The repo is public: attach synthetic fixtures only.
- **Add an image to the repo only when a doc needs it.** That means a tracked Markdown/HTML file embeds it, the site build
  reads it (`site/assets/screenshots/manifest.json`), or a test reads it as a golden. Embed it from that doc in the same PR
  and add it with `git add -f` (`docs/screenshots/` and `docs/review/` ignore new media on purpose).
- **Check:** `python3 scripts/check-doc-images.py` fails on a tracked image nothing needs and on a doc that embeds a missing
  image. Run it before committing; CI runs it too.
- Do not rewrite history to remove old images; just delete them at the tip.

The platform e2e skills (`.claude/skills/chirp-android-e2e`, `.claude/skills/chirp-ios-e2e`) repeat this for their flows.
