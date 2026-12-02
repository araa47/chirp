#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.14"
# dependencies = ["jiwer==4.0.0", "regex==2026.11.23", "more-itertools==11.2.1"]
# [tool.uv]
# exclude-newer = "2026-11-25T00:00:00Z"
# ///
"""Common scorer for the chirp English STT benchmark. Every engine is scored by this file only.

Input: corpus/manifest.jsonl plus one or more result JSONL files (see results_schema.json).
Outputs include a JSON report and Markdown summary with, per config:
pooled WER per domain and per group, empty-speech and negative-hallucination counts,
repeat determinism, warm/cold latency, RTF, stop-to-final, memory, and a paired bootstrap of
the WER delta against the baseline config.

    uv run --script score.py --manifest corpus/manifest.jsonl results/*.jsonl \
        --baseline 'm5pro|parakeet-mlx|mlx-community/parakeet-tdt-0.6b-v2@8ae1553|fp16|greedy' \
        --json report.json --md report.md
    uv run --script score.py --selftest

Normalization ("chirp-v1"): parentheses become spaces (their words are kept), then OpenAI Whisper
EnglishTextNormalizer (vendored from openai/whisper tag v20250625, commit
31243bad24cc746f07d4c8bfdd2d974872cb1803), then three folds applied to both sides:
"ok" -> "okay"; clock times "3 30" / "3.30" -> "330" (the normalizer maps "3:30" -> "3 30" and
"three thirty" -> "330", and en-GB/AU "7.45" would otherwise stay a decimal); and runs of 2+
spaced single letters "a p i" -> "api".
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from whisper_normalizer import EnglishTextNormalizer  # noqa: E402

NORMALIZATION = "chirp-v1"
_whisper = EnglishTextNormalizer()
_CLOCK = re.compile(r"\b(\d{1,2})[ .](\d{2})\b")
_OKAY = re.compile(r"\bok\b")
_LETTERS = re.compile(r"\b[a-z](?: [a-z]\b)+")

# Domain groups used for headline numbers. "short" = the 2-10 s dictation-length clips.
GROUPS = {
    "short-all": ["ls-clean", "ls-other", "fleurs", "synthetic"],
    "short-human": ["ls-clean", "ls-other", "fleurs"],
    "long-all": ["long-human", "long-synthetic"],
}


def chirp_normalize(text: str | None) -> str:
    # The Whisper normalizer deletes "(...)" as a sound annotation; FLEURS references put spoken
    # words in parentheses, so keep their content. "[...]" / "<...>" annotations are still removed.
    t = _whisper(re.sub(r"[()]", " ", text or ""))
    t = _OKAY.sub("okay", t)
    t = _CLOCK.sub(r"\1\2", t)
    t = _LETTERS.sub(lambda m: m.group(0).replace(" ", ""), t)
    return re.sub(r"\s+", " ", t).strip()


def edits(ref: str, hyp: str) -> tuple[int, int, int, int]:
    """(substitutions, deletions, insertions, ref_words) on normalized text."""
    import jiwer

    r, h = chirp_normalize(ref), chirp_normalize(hyp)
    if not r:
        return 0, 0, len(h.split()), 0
    if not h:
        n = len(r.split())
        return 0, n, 0, n
    o = jiwer.process_words(r, h)
    return o.substitutions, o.deletions, o.insertions, len(r.split())


def config_key(row: dict) -> str:
    return "|".join(
        str(row.get(k, "")) for k in ("machine", "engine", "model", "precision", "decoding")
    )


def pctl(xs: list[float], q: float) -> float | None:
    """Nearest-rank percentile."""
    if not xs:
        return None
    xs = sorted(xs)
    return xs[max(0, min(len(xs) - 1, int(-(-q * len(xs) // 1)) - 1))]


def med(xs):
    return statistics.median(xs) if xs else None


def load_manifest(path: Path) -> dict[str, dict]:
    return {c["id"]: c for c in map(json.loads, path.read_text().splitlines())}


def load_results(paths: list[Path]) -> list[dict]:
    rows = []
    for p in paths:
        for i, line in enumerate(p.read_text().splitlines()):
            if line.strip():
                row = json.loads(line)
                row.setdefault("_src", f"{p.name}:{i + 1}")
                rows.append(row)
    return rows


def accuracy_hyps(rows: list[dict], manifest: dict) -> tuple[dict, dict]:
    """One hypothesis per (config, mode, clip): the first warm repeat; count repeat drift."""
    hyp, variants = {}, defaultdict(set)
    for r in sorted(rows, key=lambda r: (r.get("repeat", 0), r.get("cold", False))):
        if r["clip_id"] not in manifest or r.get("error"):
            continue
        k = (config_key(r), r.get("mode", "batch"), r["clip_id"])
        if r.get("cold"):
            continue
        variants[k].add(chirp_normalize(r.get("hypothesis")))
        if k not in hyp:
            hyp[k] = r.get("hypothesis") or ""
    for r in rows:  # a config measured only cold still gets scored
        k = (config_key(r), r.get("mode", "batch"), r["clip_id"])
        if r["clip_id"] in manifest and not r.get("error") and k not in hyp:
            hyp[k] = r.get("hypothesis") or ""
    return hyp, {k: len(v) for k, v in variants.items()}


def pooled(clip_edits: dict[str, tuple], ids: list[str]) -> dict:
    s = d = i = n = 0
    for cid in ids:
        if cid in clip_edits:
            a, b, c, w = clip_edits[cid]
            s, d, i, n = s + a, d + b, i + c, n + w
    return {
        "wer": (s + d + i) / n if n else None,
        "sub": s,
        "del": d,
        "ins": i,
        "ref_words": n,
        "clips": sum(1 for c in ids if c in clip_edits),
    }


def bootstrap_delta(base: dict, cand: dict, ids: list[str], reps=2000, seed=0) -> dict:
    """Paired bootstrap over clips of pooled-WER(candidate) - pooled-WER(baseline)."""
    ids = [c for c in ids if c in base and c in cand and base[c][3]]
    if not ids:
        return {}
    rng = random.Random(seed)

    def wer(e, sample):
        n = sum(e[c][3] for c in sample)
        return sum(sum(e[c][:3]) for c in sample) / n

    point = wer(cand, ids) - wer(base, ids)
    deltas = sorted(
        wer(cand, s) - wer(base, s) for s in ([rng.choice(ids) for _ in ids] for _ in range(reps))
    )
    better = sum(1 for c in ids if sum(cand[c][:3]) < sum(base[c][:3]))
    worse = sum(1 for c in ids if sum(cand[c][:3]) > sum(base[c][:3]))
    return {
        "delta_wer": point,
        "ci95": [deltas[int(0.025 * reps)], deltas[int(0.975 * reps) - 1]],
        "clips": len(ids),
        "clips_better": better,
        "clips_worse": worse,
    }


def score(manifest: dict, rows: list[dict], baseline: str | None) -> dict:
    hyp, nvariants = accuracy_hyps(rows, manifest)
    configs = sorted({(k[0], k[1]) for k in hyp})
    domains = sorted({c["domain"] for c in manifest.values()})
    by_domain = {d: [cid for cid, c in manifest.items() if c["domain"] == d] for d in domains}
    report = {"normalization": NORMALIZATION, "manifest_sha256": None, "configs": {}}
    all_edits = {}
    for cfg, mode in configs:
        e = {
            cid: edits(manifest[cid]["reference"], hyp[(cfg, mode, cid)])
            for cid in manifest
            if (cfg, mode, cid) in hyp and not manifest[cid]["expect_empty"]
        }
        all_edits[(cfg, mode)] = e
        speech = [cid for cid in e if manifest[cid]["ref_words"]]
        negatives = [
            cid for cid, c in manifest.items() if c["expect_empty"] and (cfg, mode, cid) in hyp
        ]
        out = {
            "mode": mode,
            "domains": {d: pooled(e, ids) for d, ids in by_domain.items() if d not in ("edge",)},
            "groups": {
                g: pooled(e, sum((by_domain.get(d, []) for d in ds), []))
                for g, ds in GROUPS.items()
            },
            "edge": {
                cid.split("/", 1)[1]: (
                    sum(e[cid][:3]) / e[cid][3]
                    if cid in e
                    else len(chirp_normalize(hyp[(cfg, mode, cid)]).split())
                )
                for cid in by_domain.get("edge", [])
                if (cfg, mode, cid) in hyp
            },
            "empty_on_speech": sorted(
                c for c in speech if not chirp_normalize(hyp[(cfg, mode, c)])
            ),
            "nonempty_negatives": sorted(
                c for c in negatives if chirp_normalize(hyp[(cfg, mode, c)])
            ),
            "missing_clips": sorted(set(manifest) - {k[2] for k in hyp if k[:2] == (cfg, mode)}),
            "nondeterministic_clips": sorted(
                k[2] for k, v in nvariants.items() if k[:2] == (cfg, mode) and v > 1
            ),
        }
        out["latency"] = latency(
            [r for r in rows if config_key(r) == cfg and r.get("mode", "batch") == mode], manifest
        )
        report["configs"][f"{cfg}#{mode}"] = out
    if baseline:
        for (cfg, mode), e in all_edits.items():
            b = all_edits.get((baseline, mode)) or all_edits.get((baseline, "batch"))
            if b is None or cfg == baseline:
                continue
            report["configs"][f"{cfg}#{mode}"]["vs_baseline"] = {
                g: bootstrap_delta(b, e, sum((by_domain.get(d, []) for d in ds), []))
                for g, ds in GROUPS.items()
            }
    return report


def latency(rows: list[dict], manifest: dict) -> dict:
    """Warm: per-clip median over warm repeats, then p50/p90 across clips. Cold: as observed."""

    def per_clip(field, split):
        vals = defaultdict(list)
        for r in rows:
            c = manifest.get(r["clip_id"])
            if (
                c
                and c["split"] == split
                and not r.get("cold")
                and not r.get("error")
                and not r.get("control")
                and r.get(field) is not None
            ):
                vals[r["clip_id"]].append(r[field])
        return {cid: statistics.median(v) for cid, v in vals.items()}

    out = {}
    for split in ("short", "long", "edge"):
        for field in ("latency_ms", "stop_to_final_ms", "first_partial_ms"):
            pc = per_clip(field, split)
            if not pc:
                continue
            xs = list(pc.values())
            rtf = [pc[c] / 1000 / manifest[c]["duration_s"] for c in pc]
            out[f"{split}.{field}"] = {
                "p50": med(xs),
                "p90": pctl(xs, 0.9),
                "p95": pctl(xs, 0.95),
                "max": max(xs),
                "clips": len(xs),
                "rtf_p50": med(rtf),
            }
    cold = [r for r in rows if r.get("cold")]
    out["cold"] = {
        "load_s": med([r["load_s"] for r in cold if r.get("load_s") is not None]),
        "first_call_ms": med([r["latency_ms"] for r in cold if r.get("latency_ms") is not None]),
        "observations": len(cold),
    }
    for f in ("rss_peak_mib", "footprint_mib", "accel_peak_mib"):
        xs = [r[f] for r in rows if r.get(f) is not None]
        if xs:
            out[f] = max(xs)
    return out


def fmt_pct(x):
    return "–" if x is None else f"{100 * x:.2f}%"


def fmt_ms(x):
    return "–" if x is None else (f"{x:.0f}" if x >= 10 else f"{x:.1f}")


def markdown(report: dict) -> str:
    lines = [
        f"Normalization `{report['normalization']}`. WER is pooled word edits per reference word.\n"
    ]
    doms = ["ls-clean", "ls-other", "fleurs", "synthetic", "long-human", "long-synthetic"]
    lines.append(
        "| Config | Mode | "
        + " | ".join(doms)
        + " | short-all | long-all | Δ short-all vs base (95% CI) | empty speech "
        + "| neg. hallucinations |"
    )
    lines.append("|---|---|" + "---:|" * (len(doms) + 5))
    for k, c in report["configs"].items():
        vb = c.get("vs_baseline", {}).get("short-all", {})
        delta = (
            f"{100 * vb['delta_wer']:+.2f} pp "
            f"[{100 * vb['ci95'][0]:+.2f}, {100 * vb['ci95'][1]:+.2f}]"
            if vb
            else "baseline"
            if "vs_baseline" not in c
            else "–"
        )
        lines.append(
            f"| `{k.split('#')[0]}` | {c['mode']} | "
            + " | ".join(fmt_pct(c["domains"].get(d, {}).get("wer")) for d in doms)
            + f" | {fmt_pct(c['groups']['short-all']['wer'])}"
            + f" | {fmt_pct(c['groups']['long-all']['wer'])}"
            + f" | {delta} | {len(c['empty_on_speech'])} | {len(c['nonempty_negatives'])} |"
        )
    lines.append(
        "\n| Config | Mode | short p50 / p95 ms | long p50 / p95 ms | short RTF p50 "
        "| cold load s | cold first call ms | peak RSS MiB |"
    )
    lines.append("|---|---|---:|---:|---:|---:|---:|---:|")
    for key, config in report["configs"].items():
        summary = config["latency"]
        field = "latency_ms" if config["mode"] == "batch" else "stop_to_final_ms"
        short = summary.get(f"short.{field}", {})
        long = summary.get(f"long.{field}", {})
        rtf = short.get("rtf_p50") if field == "latency_ms" else None
        load = summary["cold"]["load_s"]
        lines.append(
            f"| `{key.split('#')[0]}` | {config['mode']} | "
            f"{fmt_ms(short.get('p50'))} / {fmt_ms(short.get('p95'))} | "
            f"{fmt_ms(long.get('p50'))} / {fmt_ms(long.get('p95'))} | "
            f"{f'{rtf:.4f}' if rtf is not None else '–'} | "
            f"{f'{load:.3f}' if load is not None else '–'} | "
            f"{fmt_ms(summary['cold']['first_call_ms'])} | {fmt_ms(summary.get('rss_peak_mib'))} |"
        )
    return "\n".join(lines) + "\n"


def selftest() -> None:
    cases = [
        ("The meeting is at three thirty.", "The meeting is at 3:30."),
        ("leaves at seven forty five", "leaves at 7.45"),
        (
            "Our flight leaves at seven forty five from gate twelve.",
            "Our flight leaves at 7:45 from gate 12.",
        ),
        ("The total comes to two hundred and forty dollars", "The total comes to $240"),
        ("Sales grew by eighteen percent", "Sales grew by 18%"),
        ("We expect about three thousand visitors", "We expect about 3,000 visitors"),
        ("The API returns JSON", "The A.P.I. returns JSON"),
        ("I will call you", "I'll call you"),
        ("HE HAD A SECOND CHANCE", "He had a 2nd chance."),
        ("Hi Maria, thanks!", "hi maria thanks"),
        ("um so the colour", "so the color"),
        (
            "stand your ground (cultural differences or not, it is ok!)",
            "stand your ground, cultural differences or not, it is okay.",
        ),
        ("[BLANK_AUDIO] hello", "hello"),
    ]
    bad = [
        (a, b, chirp_normalize(a), chirp_normalize(b))
        for a, b in cases
        if chirp_normalize(a) != chirp_normalize(b)
    ]
    for row in bad:
        print("MISMATCH", row)
    assert edits("red green blue gold", "red grey blue") == (1, 1, 0, 4)
    assert edits("", "hello there") == (0, 0, 2, 0)
    assert edits("red green", "") == (0, 2, 0, 2)
    h = hashlib.sha256(
        Path(__file__).with_name("whisper_normalizer").joinpath("english.py").read_bytes()
    ).hexdigest()
    assert h == "2898e4672aeefc9f44cb4de38c115cdf286f5b35ae321433467a7674ce8841d0", h
    print(
        "selftest:", "FAIL" if bad else "ok", f"({len(cases) - len(bad)}/{len(cases)} equivalences)"
    )
    if bad:
        raise SystemExit(1)


if __name__ == "__main__":
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    ap.add_argument("results", nargs="*", type=Path)
    ap.add_argument("--manifest", type=Path, default=Path("corpus/manifest.jsonl"))
    ap.add_argument("--baseline", help="config key machine|engine|model|precision|decoding")
    ap.add_argument("--json", type=Path)
    ap.add_argument("--md", type=Path)
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args()
    if a.selftest:
        selftest()
        raise SystemExit(0)
    m = load_manifest(a.manifest)
    rep = score(m, load_results(a.results), a.baseline)
    rep["manifest_sha256"] = hashlib.sha256(a.manifest.read_bytes()).hexdigest()
    if a.json:
        a.json.write_text(json.dumps(rep, indent=2) + "\n")
    md = markdown(rep)
    if a.md:
        a.md.write_text(md)
    print(md)
