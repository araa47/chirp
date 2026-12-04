#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.14"
# dependencies = ["numpy==2.5.4", "regex==2026.11.23", "more-itertools==11.2.1"]
# [tool.uv]
# exclude-newer = "2026-11-25T00:00:00Z"
# ///
"""Build the fixed English STT benchmark corpus (public human speech + stock-TTS dictation).

Everything is deterministic: selection uses sha256 keys over utterance ids (no RNG), audio is
decoded losslessly to 16 kHz mono s16le WAV with a fixed header, and every file is hashed.

    uv run --script build_corpus.py --downloads ./downloads --out ./corpus
    uv run --script build_corpus.py --out ./corpus --no-synth     # Linux: human speech only

Sources (all fetched over HTTPS from the canonical host and checked against published hashes):
  LibriSpeech test-clean / test-other  https://www.openslr.org/12/  (CC BY 4.0)
  FLEURS en_us test                    https://huggingface.co/datasets/google/fleurs (CC BY 4.0)
  Synthetic dictation                  macOS `say` stock voices; prompts in dictation_prompts.json

Never reads a microphone, a user's recordings, dictation history or cloned voices.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import platform
import subprocess
import sys
import tarfile
import urllib.request
import wave
from collections import defaultdict
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from score import chirp_normalize  # noqa: E402

SR = 16000
SALT = "chirp-stt-2026-12"
FLEURS_REV = "70bb2e84b976b7e960aa89f1c648e09c59f894dd"
ARCHIVES = {
    "test-clean.tar.gz": {
        "url": "https://www.openslr.org/resources/12/test-clean.tar.gz",
        "md5": "32fa31d27d2e1cad72775fee3f4849a9",
    },
    "test-other.tar.gz": {
        "url": "https://www.openslr.org/resources/12/test-other.tar.gz",
        "md5": "fb5a50374b501bb3bac4815ee91d3135",
    },
    "fleurs-en_us-test.tar.gz": {
        "url": f"https://huggingface.co/datasets/google/fleurs/resolve/{FLEURS_REV}"
        "/data/en_us/audio/test.tar.gz",
        "sha256": "d9c2e37b41aacd41bc283554a0a82b5476b36887049774ecb2819dcaaa55a356",
    },
    "fleurs-en_us-test.tsv": {
        "url": f"https://huggingface.co/datasets/google/fleurs/resolve/{FLEURS_REV}"
        "/data/en_us/test.tsv",
        "sha256": "74c046239374deeb60fa63f258f907388093a32bcaa3140965f70ef05c79f7ca",
    },
}
LS_LICENSE = "CC-BY-4.0 (LibriSpeech, Panayotov et al. 2015; LibriVox public-domain recordings)"
FLEURS_LICENSE = "CC-BY-4.0 (FLEURS, Conneau et al. 2022)"
TTS_LICENSE = (
    "Generated locally with macOS system voices; do not publish or commit the audio "
    "(macOS SLA limits System Voices output to personal, non-commercial use). Regenerate instead."
)


def key(text: str) -> str:
    return hashlib.sha256(f"{SALT}:{text}".encode()).hexdigest()


def file_hash(path: Path, algo: str) -> str:
    h = hashlib.new(algo)
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def fetch(downloads: Path) -> None:
    downloads.mkdir(parents=True, exist_ok=True)
    for name, spec in ARCHIVES.items():
        path = downloads / name
        if not path.exists():
            print(f"download {spec['url']}", file=sys.stderr)
            tmp = path.with_suffix(path.suffix + ".part")
            urllib.request.urlretrieve(spec["url"], tmp)
            tmp.rename(path)
        for algo in ("md5", "sha256"):
            if spec.get(algo) and file_hash(path, algo) != spec[algo]:
                raise SystemExit(f"{name}: {algo} mismatch (expected {spec[algo]})")


def extract(archive: Path, dest: Path) -> Path:
    marker = dest / f".extracted-{archive.name}"
    if not marker.exists():
        dest.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as tar:
            tar.extractall(dest, filter="data")
        marker.touch()
    return dest


def decode(path: Path) -> np.ndarray:
    """Any input -> int16 mono 16 kHz via ffmpeg (lossless for 16 kHz FLAC/PCM sources)."""
    raw = subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-v",
            "error",
            "-i",
            str(path),
            "-f",
            "s16le",
            "-ac",
            "1",
            "-ar",
            str(SR),
            "-acodec",
            "pcm_s16le",
            "-",
        ],
        check=True,
        capture_output=True,
    ).stdout
    return np.frombuffer(raw, dtype="<i2").copy()


def probe_rate(path: Path) -> int:
    out = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "a:0",
            "-show_entries",
            "stream=sample_rate,channels",
            "-of",
            "csv=p=0",
            str(path),
        ],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    return int(out.split(",")[0])


def flac_seconds(path: Path) -> float:
    """Duration from the FLAC STREAMINFO block (no decode)."""
    with path.open("rb") as f:
        head = f.read(42)
    assert head[:4] == b"fLaC", path
    info = head[8:42]
    rate = (info[10] << 12) | (info[11] << 4) | (info[12] >> 4)
    total = ((info[13] & 0x0F) << 32) | int.from_bytes(info[14:18], "big")
    return total / rate


def write_wav(path: Path, pcm: np.ndarray) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm.astype("<i2").tobytes())


# ---------------------------------------------------------------- LibriSpeech


def librispeech(root: Path, subset: str):
    base = root / "LibriSpeech" / subset
    genders = {}
    for line in (root / "LibriSpeech" / "SPEAKERS.TXT").read_text().splitlines():
        if line.startswith(";"):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) >= 3:
            genders[parts[0]] = parts[1]
    utts = []
    for trans in sorted(base.glob("*/*/*.trans.txt")):
        for line in trans.read_text().splitlines():
            uid, text = line.split(" ", 1)
            spk, chap, _ = uid.split("-")
            flac = trans.parent / f"{uid}.flac"
            utts.append(
                {
                    "uid": uid,
                    "speaker": spk,
                    "chapter": chap,
                    "text": text,
                    "flac": flac,
                    "seconds": flac_seconds(flac),
                    "gender": genders.get(spk, "?"),
                }
            )
    return utts


def select_ls_short(utts, per_speaker_buckets):
    by_spk = defaultdict(list)
    for u in utts:
        if 2.0 <= u["seconds"] <= 10.0:
            by_spk[u["speaker"]].append(u)
    chosen = []
    for spk in sorted(by_spk):
        pool = sorted(by_spk[spk], key=lambda u: key(u["uid"]))
        picked = []
        for lo, hi in per_speaker_buckets:
            for u in pool:
                if lo <= u["seconds"] < hi and u not in picked:
                    picked.append(u)
                    break
            else:  # bucket empty for this speaker: take the next unused clip
                rest = [u for u in pool if u not in picked]
                if rest:
                    picked.append(rest[0])
        chosen += picked
    return chosen


def select_ls_long_natural(utts, n):
    pool = sorted((u for u in utts if 30.0 <= u["seconds"] <= 60.0), key=lambda u: key(u["uid"]))
    out, speakers = [], set()
    for u in pool:
        if u["speaker"] not in speakers:
            out.append(u)
            speakers.add(u["speaker"])
        if len(out) == n:
            break
    return out


def select_ls_concat(utts, gender, exclude_speakers, lo=45.0, hi=60.0, gap=0.3):
    """Consecutive utterances of one chapter, in reading order, until lo..hi seconds."""
    by_chap = defaultdict(list)
    for u in utts:
        by_chap[(u["speaker"], u["chapter"])].append(u)
    for spk, chap in sorted(by_chap, key=lambda k: key(f"{k[0]}-{k[1]}")):
        if spk in exclude_speakers or (gender and by_chap[(spk, chap)][0]["gender"] != gender):
            continue
        run, total = [], 0.0
        for u in sorted(by_chap[(spk, chap)], key=lambda u: u["uid"]):
            if u["seconds"] > 30.0:  # keep long naturals separate
                run, total = [], 0.0
                continue
            extra = u["seconds"] + (gap if run else 0.0)
            if total + extra > hi:
                if total >= lo:
                    break
                run, total = [], 0.0
                continue
            run.append(u)
            total += extra
            if total >= lo:
                break
        if total >= lo:
            return run
    raise SystemExit(f"no chapter run for gender {gender}")


# ---------------------------------------------------------------- FLEURS


def fleurs(root: Path, tsv: Path):
    rows = []
    for line in tsv.read_text().splitlines():
        cols = line.split("\t")
        sid, fname, raw, _norm, _chars, nsamp, gender = cols
        rows.append(
            {
                "sentence_id": sid,
                "file": fname,
                "text": raw,
                "gender": gender,
                "seconds": int(nsamp) / SR,
                "path": root / "test" / fname,
            }
        )
    return rows


def select_fleurs(rows, per_gender):
    out, used = [], set()
    for gender in ("FEMALE", "MALE"):
        pool = sorted(
            (r for r in rows if r["gender"] == gender and 2.0 <= r["seconds"] <= 10.0),
            key=lambda r: key(r["file"]),
        )
        count = 0
        for r in pool:
            if r["sentence_id"] in used:
                continue
            out.append(r)
            used.add(r["sentence_id"])
            count += 1
            if count == per_gender:
                break
    return out


# ---------------------------------------------------------------- synthetic (macOS say)


def say_pcm(text: str, voice: str, rate: int, tmp: Path) -> np.ndarray:
    out = tmp / "say.wav"
    subprocess.run(
        [
            "say",
            "-v",
            voice,
            "-r",
            str(rate),
            "-o",
            str(out),
            "--file-format=WAVE",
            "--data-format=LEI16@16000",
            text,
        ],
        check=True,
    )
    with wave.open(str(out), "rb") as w:
        assert w.getframerate() == SR and w.getnchannels() == 1 and w.getsampwidth() == 2
        pcm = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").copy()
    out.unlink()
    return pcm


def short_name(voice: str) -> str:
    return voice.split(" ")[0].lower()


def pink_noise(n: int, seed: int) -> np.ndarray:
    rng = np.random.Generator(np.random.PCG64(seed))
    white = rng.standard_normal(n)
    spectrum = np.fft.rfft(white)
    f = np.fft.rfftfreq(n, 1 / SR)
    f[0] = f[1]
    pink = np.fft.irfft(spectrum / np.sqrt(f), n)
    return pink / np.sqrt(np.mean(pink**2))


def at_dbfs(x: np.ndarray, dbfs: float) -> np.ndarray:
    return x * (32768 * 10 ** (dbfs / 20))


def mix_snr(speech: np.ndarray, snr_db: float, seed: int) -> np.ndarray:
    s = speech.astype(np.float64)
    rms = np.sqrt(np.mean(s**2))
    noise = pink_noise(len(s), seed) * rms / 10 ** (snr_db / 20)
    return np.clip(np.round(s + noise), -32768, 32767).astype("<i2")


# ---------------------------------------------------------------- build


def entry(out: Path, rel: str, pcm: np.ndarray, **meta) -> dict:
    path = out / rel
    write_wav(path, pcm)
    ref = meta.get("reference", "")
    norm = chirp_normalize(ref)
    return {
        "id": meta.pop("id"),
        "domain": meta.pop("domain"),
        "subdomain": meta.pop("subdomain", ""),
        "split": meta.pop("split"),
        "path": rel,
        "sha256": file_hash(path, "sha256"),
        "bytes": path.stat().st_size,
        "samples": int(len(pcm)),
        "duration_s": round(len(pcm) / SR, 3),
        "sample_rate": SR,
        "reference": meta.pop("reference", ""),
        "reference_norm": norm,
        "ref_words": len(norm.split()),
        "expect_empty": not norm,
        **meta,
    }


def build(args) -> None:
    out: Path = args.out
    dl: Path = args.downloads
    fetch(dl)
    ls_root = dl / "extract"
    extract(dl / "test-clean.tar.gz", ls_root)
    extract(dl / "test-other.tar.gz", ls_root)
    fl_root = extract(dl / "fleurs-en_us-test.tar.gz", dl / "extract-fleurs")
    clips: list[dict] = []

    def ls_entry(u, domain, split, subset):
        pcm = decode(u["flac"])
        return entry(
            out,
            f"audio/{domain}/{u['uid']}.wav",
            pcm,
            id=f"{domain}/{u['uid']}",
            domain=domain,
            split=split,
            reference=u["text"],
            speaker=f"librispeech:{u['speaker']}",
            gender=u["gender"],
            locale="en",
            license=LS_LICENSE,
            source={
                "dataset": f"LibriSpeech {subset}",
                "archive": ARCHIVES[f"{subset}.tar.gz"]["url"],
                "members": [str(u["flac"].relative_to(ls_root))],
            },
        )

    clean = librispeech(ls_root, "test-clean")
    other = librispeech(ls_root, "test-other")
    for u in select_ls_short(clean, [(2.0, 5.0), (5.0, 10.0001)]):
        clips.append(ls_entry(u, "ls-clean", "short", "test-clean"))
    for u in select_ls_short(other, [(2.0, 10.0001)]):
        clips.append(ls_entry(u, "ls-other", "short", "test-other"))

    for u in select_ls_long_natural(clean, 2):
        clips.append(
            ls_entry(u, "long-human", "long", "test-clean") | {"subdomain": "ls-clean-natural"}
        )

    long_specs = [("test-clean", clean, "F"), ("test-clean", clean, "M"), ("test-other", other, "")]
    used_spk = {c["speaker"].split(":")[1] for c in clips if c["split"] == "long"}
    for subset, utts, gender in long_specs:
        run = select_ls_concat(utts, gender, used_spk)
        used_spk.add(run[0]["speaker"])
        gap = np.zeros(int(0.3 * SR), dtype="<i2")
        parts = []
        for i, u in enumerate(run):
            if i:
                parts.append(gap)
            parts.append(decode(u["flac"]))
        name = f"{run[0]['uid']}_to_{run[-1]['uid'].split('-')[-1]}"
        sub = "ls-clean-concat" if subset == "test-clean" else "ls-other-concat"
        clips.append(
            entry(
                out,
                f"audio/long-human/{name}.wav",
                np.concatenate(parts),
                id=f"long-human/{name}",
                domain="long-human",
                subdomain=sub,
                split="long",
                reference=" ".join(u["text"] for u in run),
                speaker=f"librispeech:{run[0]['speaker']}",
                gender=run[0]["gender"],
                locale="en",
                license=LS_LICENSE,
                source={
                    "dataset": f"LibriSpeech {subset}",
                    "archive": ARCHIVES[f"{subset}.tar.gz"]["url"],
                    "members": [str(u["flac"].relative_to(ls_root)) for u in run],
                    "join": "consecutive utterances of one chapter, 0.3 s digital silence between",
                },
            )
        )

    for r in select_fleurs(fleurs(fl_root, dl / "fleurs-en_us-test.tsv"), 20):
        rate = probe_rate(r["path"])
        pcm = decode(r["path"])
        stem = Path(r["file"]).stem
        clips.append(
            entry(
                out,
                f"audio/fleurs/{stem}.wav",
                pcm,
                id=f"fleurs/{stem}",
                domain="fleurs",
                split="short",
                reference=r["text"],
                speaker=f"fleurs:{r['sentence_id']}:{stem}",
                gender=r["gender"][0],
                locale="en_us",
                license=FLEURS_LICENSE,
                source={
                    "dataset": "FLEURS en_us test",
                    "archive": ARCHIVES["fleurs-en_us-test.tar.gz"]["url"],
                    "members": [f"test/{r['file']}"],
                    "source_rate": rate,
                    "fleurs_sentence_id": r["sentence_id"],
                },
            )
        )

    if not args.no_synth:
        clips += synth(out)

    clips.sort(key=lambda c: c["id"])
    write_outputs(out, clips, dl)


def synth(out: Path) -> list[dict]:
    if platform.system() != "Darwin":
        raise SystemExit("synthetic dictation needs macOS `say`; pass --no-synth")
    prompts = json.loads((HERE / "dictation_prompts.json").read_text())
    voices = prompts["voices"]
    tmp = out / ".tmp"
    tmp.mkdir(parents=True, exist_ok=True)
    clips = []
    subs = []
    for p in prompts["short"]:
        if p["sub"] not in subs:
            subs.append(p["sub"])
    counters = defaultdict(int)
    cache = {}
    for p in prompts["short"]:
        s, j = subs.index(p["sub"]), counters[p["sub"]]
        counters[p["sub"]] += 1
        v = voices[(j + s) % len(voices)]
        pcm = say_pcm(p["text"], v["voice"], v["rate"], tmp)
        cid = f"{p['sub']}-{j:02d}-{short_name(v['voice'])}"
        cache[cid] = (pcm, p["text"], v)
        clips.append(
            entry(
                out,
                f"audio/synthetic/{cid}.wav",
                pcm,
                id=f"synthetic/{cid}",
                domain="synthetic",
                subdomain=p["sub"],
                split="short",
                reference=p["text"],
                speaker=f"tts:say:{v['voice']}",
                gender="",
                locale=v["locale"],
                license=TTS_LICENSE,
                source={
                    "generator": "macOS say",
                    "voice": v["voice"],
                    "rate": v["rate"],
                    "prompt_file": "dictation_prompts.json",
                },
            )
        )
    for p in prompts["long"]:
        pcm = say_pcm(p["text"], p["voice"], p["rate"], tmp)
        cid = f"{p['sub']}-{short_name(p['voice'])}"
        loc = next(v["locale"] for v in voices if v["voice"] == p["voice"])
        clips.append(
            entry(
                out,
                f"audio/long-synthetic/{cid}.wav",
                pcm,
                id=f"long-synthetic/{cid}",
                domain="long-synthetic",
                subdomain=p["sub"],
                split="long",
                reference=p["text"],
                speaker=f"tts:say:{p['voice']}",
                gender="",
                locale=loc,
                license=TTS_LICENSE,
                source={
                    "generator": "macOS say",
                    "voice": p["voice"],
                    "rate": p["rate"],
                    "prompt_file": "dictation_prompts.json",
                },
            )
        )

    # Edge cases: onset after silence, a long mid-utterance pause, noise, and speech-free negatives.
    def edge(cid, pcm, ref, sub, how, base=None):
        v = cache[base][2] if base else None
        clips.append(
            entry(
                out,
                f"audio/edge/{cid}.wav",
                pcm,
                id=f"edge/{cid}",
                domain="edge",
                subdomain=sub,
                split="edge",
                reference=ref,
                speaker=f"tts:say:{v['voice']}" if v else "none",
                gender="",
                locale=v["locale"] if v else "",
                license=TTS_LICENSE,
                source={"generator": how, "base_clip": f"synthetic/{base}" if base else None},
            )
        )

    z = lambda s: np.zeros(int(s * SR), dtype="<i2")  # noqa: E731

    def base(prefix):  # by prompt position, so a voice-table change cannot break it
        return next(c for c in cache if c.startswith(prefix + "-"))

    b1, b2a, b2b = base("note-03"), base("email-02"), base("tech-01")
    b3, b4 = base("message-04"), base("numbers-03")
    edge(
        "lead-silence-1.5s",
        np.concatenate([z(1.5), cache[b1][0]]),
        cache[b1][1],
        "onset",
        "1.5 s digital silence + base clip",
        b1,
    )
    edge(
        "mid-pause-2.0s",
        np.concatenate([cache[b2a][0], z(2.0), cache[b2b][0]]),
        f"{cache[b2a][1]} {cache[b2b][1]}",
        "pause",
        "clip + 2.0 s digital silence + clip",
        b2a,
    )
    edge(
        "pink-snr15",
        mix_snr(cache[b3][0], 15.0, 15),
        cache[b3][1],
        "noise",
        "base clip + seeded pink noise at 15 dB SNR (numpy PCG64 seed 15)",
        b3,
    )
    edge(
        "pink-snr5",
        mix_snr(cache[b4][0], 5.0, 5),
        cache[b4][1],
        "noise",
        "base clip + seeded pink noise at 5 dB SNR (numpy PCG64 seed 5)",
        b4,
    )
    edge(
        "neg-pink-45dbfs-5s",
        np.clip(np.round(at_dbfs(pink_noise(5 * SR, 45), -45)), -32768, 32767).astype("<i2"),
        "",
        "negative",
        "5 s seeded pink noise at -45 dBFS RMS (numpy PCG64 seed 45)",
    )
    edge("neg-silence-3s", z(3.0), "", "negative", "3 s digital silence")
    tmp.rmdir()
    return clips


def write_outputs(out: Path, clips: list[dict], dl: Path) -> None:
    with (out / "manifest.jsonl").open("w") as f:
        for c in clips:
            f.write(json.dumps(c, ensure_ascii=False, sort_keys=False) + "\n")
    cols = [
        "id",
        "domain",
        "subdomain",
        "split",
        "path",
        "sha256",
        "duration_s",
        "ref_words",
        "speaker",
        "gender",
        "locale",
        "expect_empty",
        "reference",
    ]
    with (out / "manifest.csv").open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols, extrasaction="ignore")
        w.writeheader()
        w.writerows(clips)
    (out / "SHA256SUMS").write_text("".join(f"{c['sha256']}  {c['path']}\n" for c in clips))
    ffmpeg = subprocess.run(["ffmpeg", "-version"], capture_output=True, text=True).stdout
    info = {
        "salt": SALT,
        "platform": platform.platform(),
        "macos": platform.mac_ver()[0] or None,
        "macos_build": subprocess.run(
            ["sw_vers", "-buildVersion"], capture_output=True, text=True
        ).stdout.strip()
        if platform.system() == "Darwin"
        else None,
        "ffmpeg": ffmpeg.splitlines()[0] if ffmpeg else None,
        "numpy": np.__version__,
        "archives": {
            n: {
                "url": s["url"],
                "md5": file_hash(dl / n, "md5"),
                "sha256": file_hash(dl / n, "sha256"),
            }
            for n, s in ARCHIVES.items()
        },
        "fleurs_revision": FLEURS_REV,
        "counts": {
            d: sum(1 for c in clips if c["domain"] == d)
            for d in sorted({c["domain"] for c in clips})
        },
        "seconds": {
            d: round(sum(c["duration_s"] for c in clips if c["domain"] == d), 1)
            for d in sorted({c["domain"] for c in clips})
        },
        "manifest_sha256": hashlib.sha256((out / "manifest.jsonl").read_bytes()).hexdigest(),
    }
    if platform.system() == "Darwin":
        voices = subprocess.run(["say", "-v", "?"], capture_output=True, text=True).stdout
        used = {c["source"].get("voice") for c in clips if isinstance(c.get("source"), dict)}
        info["say_voices"] = [
            ln for ln in voices.splitlines() if any(ln.startswith(u + " ") for u in used if u)
        ]
    (out / "build_info.json").write_text(json.dumps(info, indent=2) + "\n")
    print(json.dumps({"clips": len(clips), **info["counts"]}))


if __name__ == "__main__":
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    ap.add_argument("--downloads", type=Path, default=Path("downloads"))
    ap.add_argument("--out", type=Path, default=Path("corpus"))
    ap.add_argument("--no-synth", action="store_true", help="skip macOS-only synthetic domains")
    build(ap.parse_args())
