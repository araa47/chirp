#!/usr/bin/env python3
"""Validate a built corpus with the standard library only (works on the Linux box too).

    python3 validate_corpus.py corpus            # exit 1 on any problem

Checks: every manifest row's file exists, sha256 and byte size match, WAV is 16 kHz mono
16-bit with the stated sample count, duration matches, ids are unique, SHA256SUMS agrees,
the 2-10 s / 30-60 s split rules hold, and negatives are the only empty references.
"""

import hashlib
import json
import sys
import wave
from collections import Counter
from pathlib import Path

EXPECTED_MANIFEST_SHA256 = None  # set by the handoff; optional extra check


def main(root: Path) -> int:
    rows = [json.loads(line) for line in (root / "manifest.jsonl").read_text().splitlines()]
    problems = []
    ids = Counter(r["id"] for r in rows)
    problems += [f"duplicate id {i}" for i, n in ids.items() if n > 1]
    sums = {}
    for line in (root / "SHA256SUMS").read_text().splitlines():
        digest, path = line.split("  ", 1)
        sums[path] = digest
    for r in rows:
        p = root / r["path"]
        if not p.is_file():
            problems.append(f"{r['id']}: missing {p}")
            continue
        data = p.read_bytes()
        if hashlib.sha256(data).hexdigest() != r["sha256"]:
            problems.append(f"{r['id']}: sha256 mismatch")
        if len(data) != r["bytes"]:
            problems.append(f"{r['id']}: size mismatch")
        if sums.get(r["path"]) != r["sha256"]:
            problems.append(f"{r['id']}: SHA256SUMS disagrees")
        with wave.open(str(p)) as w:
            if (w.getframerate(), w.getnchannels(), w.getsampwidth()) != (16000, 1, 2):
                problems.append(f"{r['id']}: not 16 kHz mono s16")
            if (
                w.getnframes() != r["samples"]
                or abs(w.getnframes() / 16000 - r["duration_s"]) > 0.001
            ):
                problems.append(f"{r['id']}: sample count/duration mismatch")
        d = r["duration_s"]
        if r["split"] == "short" and not 2.0 <= d <= 10.5:
            problems.append(f"{r['id']}: short clip is {d} s")
        if r["split"] == "long" and not 30.0 <= d <= 60.0:
            problems.append(f"{r['id']}: long clip is {d} s")
        if r["expect_empty"] != (r["ref_words"] == 0) or (
            r["expect_empty"] and r["subdomain"] != "negative"
        ):
            problems.append(f"{r['id']}: empty-reference flag inconsistent")
    if set(sums) != {r["path"] for r in rows}:
        problems.append("SHA256SUMS lists different files than the manifest")
    digest = hashlib.sha256((root / "manifest.jsonl").read_bytes()).hexdigest()
    if EXPECTED_MANIFEST_SHA256 and digest != EXPECTED_MANIFEST_SHA256:
        problems.append(f"manifest sha256 {digest} != expected {EXPECTED_MANIFEST_SHA256}")
    for msg in problems:
        print("FAIL", msg)
    counts = Counter(r["domain"] for r in rows)
    secs = sum(r["duration_s"] for r in rows)
    print(
        f"{'FAIL' if problems else 'OK'}: {len(rows)} clips, {secs / 60:.1f} min, "
        f"manifest sha256 {digest}, {dict(sorted(counts.items()))}"
    )
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1] if len(sys.argv) > 1 else "corpus")))
