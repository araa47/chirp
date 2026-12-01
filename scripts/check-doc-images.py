#!/usr/bin/env python3
"""Check that tracked images are exactly the ones the repo needs, and that every image a doc embeds exists.

Screenshots are PR evidence, not repo content (see AGENTS.md). An image under docs/screenshots/ or docs/review/ is
allowed in git only when something needs it:

  * a tracked Markdown or HTML file embeds or links it,
  * the website build reads it as a source (site/assets/screenshots/manifest.json), or
  * a test reads it as a committed golden (a `committed("<name>.png")` call in mac/Tests).

The same pass fails when a tracked doc embeds a local image that is not in the tree, or names a
`docs/(screenshots|review)/...` image path that does not exist.

    python3 scripts/check-doc-images.py          # exit 1 and list problems, else print a summary
    python3 scripts/check-doc-images.py --list   # also print every kept image with the reason it is kept

Standard library only; run from anywhere inside the repository.
"""
from __future__ import annotations

import json
import posixpath
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True, cwd=Path(__file__).parent).strip())
IMAGE_EXT = (".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic")
GOVERNED = ("docs/screenshots/", "docs/review/")
# Vendored upstream and the site templates (their `{{root}}`-relative paths are validated by site/build.py) are out of scope.
SKIP_DOCS = ("android/keyboard/upstream/", "site/pages/", "site/layout.html")
EMBED = re.compile(r"""(?:\]\(|src=["']|srcset=["']|href=["'])\s*<?([^)\s"'>]+?\.(?:png|jpe?g|gif|webp|svg|heic))""", re.I)
FENCE = re.compile(r"^(```|~~~).*?^\1", re.S | re.M)
INLINE_CODE = re.compile(r"`[^`\n]*`")
PATH_MENTION = re.compile(r"docs/(?:screenshots|review)/[A-Za-z0-9_./-]*\.(?:png|jpe?g|gif|webp|heic)", re.I)


def tracked() -> list[str]:
    return subprocess.check_output(["git", "ls-files"], text=True, cwd=ROOT).splitlines()


def main() -> int:
    files = tracked()
    present = {f for f in files if (ROOT / f).exists()}
    docs = [f for f in present if f.endswith((".md", ".html")) and not f.startswith(SKIP_DOCS)]
    problems: list[str] = []
    kept: dict[str, str] = {}

    for doc in sorted(docs):
        text = (ROOT / doc).read_text(errors="ignore")
        # Examples of embed syntax inside code fences or inline code are documentation, not embeds.
        prose = INLINE_CODE.sub("", FENCE.sub("", text))
        for match in EMBED.finditer(prose):
            ref = match.group(1)
            if ref.startswith(("http://", "https://", "data:", "{{", "//")):
                continue
            ref = unquote(ref.split("#")[0].split("?")[0])
            path = ref[1:] if ref.startswith("/") else posixpath.normpath(posixpath.join(posixpath.dirname(doc), ref))
            if path not in present:
                problems.append(f"{doc}: embeds {ref}, which is not in the tree")
            elif path.startswith(GOVERNED):
                kept.setdefault(path, f"embedded by {doc}")
        # Prose that names a full path (a mention, not an embed) must still point at a real file.
        for mention in PATH_MENTION.findall(text):
            if mention not in present and "*" not in mention:
                problems.append(f"{doc}: names {mention}, which is not in the tree")

    manifest = ROOT / "site/assets/screenshots/manifest.json"
    if manifest.exists():
        for source in json.loads(manifest.read_text()):
            kept.setdefault(f"docs/screenshots/{source}", "site build source (site/assets/screenshots/manifest.json)")
    for test in (ROOT / "mac/Tests").rglob("*.swift"):
        for name in re.findall(r'committed\("([\w.-]+\.png)"\)', test.read_text()):
            kept.setdefault(f"docs/screenshots/mac/{name}", f"golden read by {test.name}")

    for path in sorted(kept):
        if path not in present:
            problems.append(f"{path}: needed ({kept[path]}) but missing")
    for image in sorted(f for f in present if f.lower().endswith(IMAGE_EXT) and f.startswith(GOVERNED)):
        if image not in kept:
            problems.append(
                f"{image}: tracked but nothing needs it. Screenshots are PR evidence, not repo content: "
                "`git rm` it and attach it to the PR (`gh pr comment <N> --attach FILE`), or embed it from the doc that needs it."
            )

    if "--list" in sys.argv:
        for path in sorted(kept):
            print(f"{path}  <- {kept[path]}")
    if problems:
        print("\n".join(problems), file=sys.stderr)
        print(f"\n{len(problems)} problem(s)", file=sys.stderr)
        return 1
    print(f"ok: {len(kept)} tracked images under docs/ are all needed; {len(docs)} docs checked, no broken image references")
    return 0


if __name__ == "__main__":
    sys.exit(main())
