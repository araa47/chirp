# Agent guidelines

## Screenshots are PR evidence, not repo content

Do not commit screenshots, screen recordings or UI renders. The repository once carried about 1,500 of them (170 MB of
tracked images) and every clone pays for that.

- **Generate into an ignored place.** Robolectric renders land in `android/app/build/screenshots/`, `mac/scripts/snapshots.sh`
  writes `build/screenshots/mac/`, emulator scripts use `$CHIRP_E2E_OUTPUT` (default `/tmp/chirp-android-e2e.*` or
  `build/screenshots/android-emulator/`), and iOS UI runs keep theirs in the `.xcresult`
  (`$CHIRP_E2E_OUT` for `ios/scripts/e2e-all.sh`). Never point a tool at `docs/`, and never `git add` a render.
- **Show it in the PR instead.** `gh pr create`, `gh pr edit` and `gh pr comment` take `--attach 'path.png#alt text'` (repeatable,
  up to 50 files, images and video): gh uploads the file and the body gets a `github.com/user-attachments/...` URL. For an
  inline image, attach the same file named by the Markdown reference. For example, create the PR with
  `gh pr create --draft --title 'UI evidence' --body-file /tmp/pr-body.md --attach '/tmp/shot.png#Notes library'`, and put
  `![Notes library](./shot.png)` in `/tmp/pr-body.md`. With `--body-file`, that relative path resolves from the body's
  directory. A local Markdown path without the matching `--attach` does not upload the image. Example comment attachments:
  `gh pr comment 123 --attach ./before.png --attach ./after.png`.
- **PR attachments are public.** This repository is public, so anyone can open them. Attach only screenshots that show synthetic or
  test data: never real dictation text, notes, names, device names, tailnet hostnames, tokens or pairing QR codes. Anything else
  stays local in `/tmp` or the evidence dir and is described in words.
- **Add an image to the repo only when a doc needs it.** That means a tracked Markdown/HTML file embeds it, the site build
  reads it (`site/assets/screenshots/manifest.json`), or a test reads it as a golden. Embed it from that doc in the same PR
  and add it with `git add -f` (`docs/screenshots/` and `docs/review/` ignore new media on purpose).
- **Check:** `python3 scripts/check-doc-images.py` fails on a tracked image nothing needs and on a doc that embeds a missing
  image. Run it before committing; CI runs it too.
- Do not rewrite history to remove old images; just delete them at the tip.

The platform e2e skills (`.claude/skills/chirp-android-e2e`, `.claude/skills/chirp-ios-e2e`) repeat this for their flows.
