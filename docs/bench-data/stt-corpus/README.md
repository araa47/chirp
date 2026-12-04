# English STT corpus and replay

This corpus has 214 clips of 16 kHz mono PCM, totaling 23.8 minutes. The short split contains 80
LibriSpeech clean clips, 33 LibriSpeech other clips, 40 FLEURS clips and 48 synthetic dictations.
Seven long clips and six edge cases cover long recordings, pauses, onset, noise and speech-free
inputs. All candidates in a comparison should use the same verified manifest and audio.

## Rebuild the corpus

Run from the repository root. Install `uv`, FFmpeg and FFprobe. The full rebuild uses macOS `say`
and the stock voices in [build_info.json](build_info.json). That file also records the OS, FFmpeg
version, archive hashes and original collection settings.

```sh
scratch=$(mktemp -d "${TMPDIR:-/tmp}/chirp-stt.XXXXXXXX")
uv run --script server/scripts/stt_bench/build_corpus.py \
  --downloads "$scratch/downloads" --out "$scratch/corpus"
python3 server/scripts/stt_bench/validate_corpus.py "$scratch/corpus"
cmp docs/bench-data/stt-corpus/manifest.jsonl "$scratch/corpus/manifest.jsonl"
```

The original manifest SHA-256 is
`f597231d29174888558e5531357591d4d3a5fd2f45f2861f62d11523bf3cc272`.
The validator checks every WAV against the generated manifest. The final `cmp` verifies an exact
rebuild. Stock voice assets may differ across macOS installs. If the comparison fails, report the
new manifest hash and replay both engines on that build. Keep generated audio and hypotheses on
the benchmark machines. A Linux-only rebuild can use `--no-synth` for the 158 human clips. Record
its manifest hash and compare that subset separately.

The LibriSpeech test-clean and test-other reference text and source members in the manifest were
selected from [OpenSLR 12](https://www.openslr.org/12/) under CC BY 4.0. Credit V. Panayotov, G. Chen,
D. Povey and S. Khudanpur, *LibriSpeech: an ASR corpus based on public domain audio books*, ICASSP
2015. The FLEURS en-US selections and references use [Google FLEURS at the pinned revision](https://huggingface.co/datasets/google/fleurs/tree/70bb2e84b976b7e960aa89f1c648e09c59f894dd)
under CC BY 4.0. Credit A. Conneau et al., *FLEURS: Few-shot Learning Evaluation of Universal
Representations of Speech*, 2022. The benchmark selects, resamples and in some cases concatenates
these public recordings. Synthetic entries and derived edges use the included prompts and macOS
System Voices. Generate them locally under the terms for the system voices. The repository
contains the text manifest, prompts and reconstruction code.

## Replay Chirp

Run an isolated checkout of the desired Chirp revision. Install with the locked server environment
in scratch. Use `--extra granite` for native Apple Silicon and `--extra onnx` for Linux. The
available Granite app engine uses the platform-selected Metal backend. The Linux production replay
uses the ONNX engine.

```sh
export UV_PROJECT_ENVIRONMENT="$scratch/server-venv"
uv sync --project server --locked --extra granite  # Apple Silicon. Use --extra onnx on Linux.
mkdir -p "$scratch/model-home"
env HOME="$scratch/model-home" XDG_DATA_HOME="$scratch/model-home" \
  "$UV_PROJECT_ENVIRONMENT/bin/chirp-server" model fetch --engine mlx
env HOME="$scratch/model-home" XDG_DATA_HOME="$scratch/model-home" \
  "$UV_PROJECT_ENVIRONMENT/bin/chirp-server" model fetch --engine granite
```

On Linux run the fetch command with `--engine onnx`. Record each printed model directory as
`mlx_dir`, `granite_dir` or `onnx_dir`. Use the pinned files returned by that model fetch.

```sh
bench=server/scripts/stt_bench
python="$UV_PROJECT_ENVIRONMENT/bin/python"
"$python" "$bench/replay.py" --corpus "$scratch/corpus" --engine mlx \
  --model-dir "$mlx_dir" --out "$scratch/mlx"
"$python" "$bench/replay.py" --corpus "$scratch/corpus" --engine granite \
  --model-dir "$granite_dir" --out "$scratch/granite"

# Linux production reference
"$python" "$bench/replay.py" --corpus "$scratch/corpus" --engine onnx --onnx-threads 4 \
  --model-dir "$onnx_dir" --out "$scratch/onnx"
```

The replay reads the explicit model directory and creates its own temporary home, loopback socket
and credentials. It selects the engine via Chirp's app factory and uses the real `/v1/stream`
route, with rolling previews, full-buffer finalization and correction disabled. Granite uses the
gate configured in the checked-out engine. Preserve the reported Chirp revision with the model
and package pins. `--smoke` exercises the selected path once on the fixed socket subset.
`--no-stream` runs batch only.

Every complete batch run takes the first warm hypothesis for WER and measures three shuffled
warm passes per clip. Three fresh processes provide cold observations with the OS page cache as
observed. Load starts after the replay's lightweight imports and ends when the selected engine
finishes loading. Batch decode time starts with float32 PCM already in memory and ends at final
text. The results also include process peak RSS, load average and, on Apple Silicon where
available, sampled physical footprint and MLX allocation peak.

The four timing clips are in [stream-subset.txt](stream-subset.txt). Each has three paced
observations after one warm-up. Audio arrives in 50 ms frames. Stop-to-final runs from the stop
send to receiving the final frame. First partial runs from the first audio send. The
[control clips](stream-controls.txt) run once with their own outcome flags and are excluded from
latency statistics. On a human-only rebuild, control coverage consists of the existing quiet
speech clips.

## Score

```sh
uv run --script "$bench/score.py" --selftest
uv run --script "$bench/score.py" --manifest "$scratch/corpus/manifest.jsonl" \
  "$scratch"/mlx/*.jsonl "$scratch"/granite/*.jsonl \
  --json "$scratch/score.json" --md "$scratch/score.md"
```

On Linux supply the ONNX result paths instead. Use `--baseline` with the exact
`machine|engine|model|precision|decoding` key to add paired bootstrap intervals. The
[scorer](../../../server/scripts/stt_bench/score.py) uses the vendored OpenAI Whisper English
normalizer under its [MIT license](../../../server/scripts/stt_bench/whisper_normalizer/LICENSE),
with the documented Chirp text adjustments. WER pools edits over reference words. The scorer also
counts empty speech and text on negative controls. Batch p50 and nearest-rank p95 operate on the
per-clip warm medians, with real-time factor equal to decode time divided by clip duration.
The loopback scorer uses the same per-clip convention. With three short clips and one long clip,
the JSONL is also suitable for reporting p50 and p95 directly over the nine short and three long
stop observations. State which convention you use.

## December 2026 results

Mainframe was an Apple M5 Pro with 64 GiB of unified memory. The Contabo KVM exposed four AMD EPYC vCPUs, AVX2, 7.8 GiB of memory and no GPU. The remote benchmark used two vCPUs and a 3,000 MiB memory limit alongside the live service. Both hosts decoded the same 214 public or stock-voice clips. Accuracy uses pooled normalized word edits. The [aggregate results](results-2026-12.json) include model revisions, runtime versions, word counts, memory peaks and cold-start observations for each configuration.

| Warm engine | Short WER | Long WER | Short batch p50 | Long batch p50 | Client short stop to final |
| --- | ---: | ---: | ---: | ---: | ---: |
| M5 Pro · Parakeet v2 MLX fp16 | 2.10% | 3.52% | 35 ms | 290 ms | 138 ms |
| M5 Pro · Granite TurboCTC Q8 + Silero 100 ms | 1.97% | 3.03% | 37 ms | 239 ms | 76 ms |
| Contabo · Parakeet v2 ONNX int8 | 2.35% | 4.85% | 922 ms | 8,236 ms | 1,571 ms |
| Contabo · Granite TurboCTC Q8 + Silero 100 ms | 2.00% | 3.03% | 1,465 ms | 10,904 ms | 5,776 ms |

Short and long WER cover 201 and seven clips respectively. The other six are edge and negative controls. Within each machine, the batch p50 uses three warm repeats per timing clip (27 short on Mac, 32 short on the VM, seven long on both). The client column compares the same three short recordings streamed in 50 ms frames, three times each, on warm WebSockets. Mac measurements used loopback. Contabo measurements include the SSH tunnel from the Mac to a disposable Chirp service. Correction was disabled. The long 30.04 s clip took 325 ms after release on Mac Parakeet and 6,226 ms on remote Parakeet. Connection setup and app text insertion were outside these clocks.

**Use Mac-local Parakeet for everyday dictation.** Its first visible preview took 174 ms, versus 777 ms with gated Granite. Granite lowered final wait by 62 ms and made four fewer normalized word errors out of 2,899 short reference words (paired 95% interval for the difference in WER, −0.54 to +0.25 percentage points). On the 48 synthetic dictation clips alone, Parakeet made four edits and Granite made six. Parakeet capitalized and punctuated all 48, while raw Granite output was lowercase without terminal punctuation. In separate one-word tests Granite returned eight blanks in 30 attempts, compared with one for Parakeet. Granite supplies text-only previews and finals. Live Notes uses its untimed speaker fallback.

**Experimental Mac option.** For 2–10 s English dictation where the final words matter more than early previews or formatting, see the [Granite installation and rollback instructions](../../../server/README.md#granite-turboctc-on-apple-silicon). Select it with `--engine granite`. Return to the usual command or pass `--engine mlx` to roll back. Existing defaults are preserved.

**Contabo.** Gated Granite was the sole complete CPU profile observed to meet both Mac baseline WERs and suppress both negative controls. The incumbent ONNX int8 was faster in batch and missed the Mac accuracy target. Prefer Mac-local routing when available. Linux Granite was tested using a research adapter. No production Linux engine change is proposed.

The Mac sweep covered 20 configurations. Seven CPU configurations supplied full-corpus accuracy; Canary's third timing pass was interrupted. Distil-Whisper CT2 produced a partial 71-clip sample, excluded from ranking. Cold starts used fresh processes with the OS file cache as observed. Granite’s research harness load excludes the production CLI’s checksum read. A 1,218-test server suite and disposable native smoke covered the optional engine. No private recordings, transcripts from live traffic, model weights or audio files are part of these results.
