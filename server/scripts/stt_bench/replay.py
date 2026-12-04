"""Replay the fixed corpus through Chirp's production engine factory and WebSocket app."""

import argparse
import asyncio
import ctypes
import json
import os
import platform
import random
import resource
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid
from datetime import UTC, datetime
from importlib.metadata import version
from pathlib import Path

STARTED = time.perf_counter()
FIXTURES = Path(__file__).resolve().parents[3] / "docs/bench-data/stt-corpus"
MODELS = {
    "mlx": {
        "repo": "mlx-community/parakeet-tdt-0.6b-v2",
        "revision": "8ae155301e23d820d82aa60d24817c900e69e487",
        "precision": "fp16",
        "decoding": "greedy+onsetfix",
        "packages": ["parakeet-mlx", "mlx"],
    },
    "onnx": {
        "repo": "istupakov/parakeet-tdt-0.6b-v2-onnx",
        "revision": "0bbb45a3365852604aef28b538a8f066f4ccaa85",
        "precision": "int8",
        "decoding": "greedy",
        "packages": ["onnx-asr", "onnxruntime"],
    },
    "granite": {
        "repo": "handy-computer/granite-speech-5.0-470m-turboctc-gguf",
        "revision": "0cf5be9f4bcd479989e6a24d142094d34d552daa",
        "precision": "q8_0",
        "decoding": "greedy+silero",
        "packages": ["transcribe-cpp", "transcribe-cpp-native", "sherpa-onnx", "sherpa-onnx-core"],
    },
}


def create_bench_app(args):
    from chirp_server.app import create_app
    from chirp_server.config import ActivityConfig, OnnxConfig, Settings

    return create_app(
        Settings(
            engine=args.engine,
            model_dir=args.model_dir,
            config_dir=Path.home() / "config",
            activity=ActivityConfig(keep=False),
            onnx=OnnxConfig(intra_op_num_threads=args.onnx_threads, inter_op_num_threads=1),
        )
    )


def manifest(args):
    rows = {}
    for line in (args.corpus / "manifest.jsonl").read_text(encoding="utf-8").splitlines():
        clip = json.loads(line)
        if clip["id"] in rows:
            raise ValueError(f"Duplicate clip ID {clip['id']}")
        rows[clip["id"]] = clip
    return rows


def audio(args, clip):
    from chirp_server.audio import decode_wav

    path = (args.corpus / clip["path"]).resolve()
    if not path.is_relative_to(args.corpus):
        raise ValueError(f"Clip {clip['id']} escapes the corpus")
    return decode_wav(path.read_bytes())


def identity(args, mode):
    profile = MODELS[args.engine]
    return {
        "machine": args.machine,
        "host_platform": platform.platform(),
        "run_id": f"{args.engine}-{mode}-{uuid.uuid4().hex[:12]}",
        "engine": args.engine,
        "chirp_source_revision": os.environ.get("CHIRP_BENCH_REVISION", "unknown"),
        "runtime_version": " ".join(f"{p}=={version(p)}" for p in ("numpy", *profile["packages"])),
        "model": f"{profile['repo']}@{profile['revision']}",
        "precision": profile["precision"],
        "decoding": profile["decoding"],
        "threads": args.onnx_threads if args.engine == "onnx" else None,
        "mode": mode,
        "path": "in-process" if mode == "batch" else "server-loopback",
    }


def record(output, base, clip, repeat, text, **fields):
    row = {
        **base,
        "clip_id": clip["id"],
        "audio_s": clip["duration_s"],
        "repeat": repeat,
        "hypothesis": text,
        "cold": False,
        "error": None,
        "timestamp": datetime.now(UTC).isoformat(),
        **fields,
    }
    output.write(json.dumps(row, ensure_ascii=False) + "\n")


def memory(engine):
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    result = {"rss_peak_mib": rss / (2**20 if sys.platform == "darwin" else 1024)}
    if (mx := getattr(engine, "mx", None)) is not None:
        result["accel_peak_mib"] = mx.get_peak_memory() / 2**20
    if sys.platform == "darwin":
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        buf = ctypes.create_string_buffer(1024)
        if libproc.proc_pid_rusage(os.getpid(), 4, buf) == 0:
            # rusage_info_v4, 16-byte UUID and the seven preceding uint64 fields.
            result["footprint_mib"] = int.from_bytes(buf.raw[72:80], "little") / 2**20
    return result


def batch(args):
    from chirp_server.audio import samples

    engine = create_bench_app(args).state.worker.engine
    engine.load()
    load = time.perf_counter() - STARTED
    rows = manifest(args)
    ids = socket_ids("stream-subset.txt", rows) if args.smoke else list(rows)
    cold = rows.get("synthetic/message-00-samantha", rows[ids[0]])
    tags = {**identity(args, "batch"), "server_engine": engine.name}
    pcm = {cid: samples(audio(args, rows[cid])) for cid in set(ids) | {cold["id"]}}
    errors = 0

    def observe(output, clip, repeat, *, first=False):
        nonlocal errors
        started = time.perf_counter()
        try:
            hypothesis = engine.transcribe(pcm[clip["id"]])
            error = None
        except Exception as exc:
            hypothesis, error = "", type(exc).__name__
            errors += 1
        ms = (time.perf_counter() - started) * 1000
        record(
            output,
            tags,
            clip,
            repeat,
            hypothesis,
            cold=first,
            latency_ms=ms,
            error=error,
            load_s=load if first else None,
            load_avg_1m=os.getloadavg()[0],
            **memory(engine),
        )

    try:
        with (args.out / f"batch-{args.child}.jsonl").open("x", buffering=1) as output:
            observe(output, cold, 0, first=True)
            if args.child == "warm":
                engine.transcribe(pcm[cold["id"]])
                for repeat in range(1 if args.smoke else 3):
                    order = ids.copy()
                    random.Random(1000 + repeat).shuffle(order)
                    for cid in order:
                        observe(output, rows[cid], repeat)
    finally:
        if (close := getattr(engine, "close", None)) is not None:
            close()
    if errors:
        raise SystemExit(f"Batch recorded {errors} engine errors")


def socket_ids(name, rows):
    return [cid for cid in (FIXTURES / name).read_text().splitlines() if cid in rows]


async def receive_final(ws, first_audio):
    first_partial = None
    while True:
        message = json.loads(await ws.recv())
        now = time.perf_counter()
        if message["type"] == "partial" and message.get("text") and first_partial is None:
            first_partial = (now - first_audio()) * 1000
        if message["type"] == "final":
            return message, now, first_partial
        if message["type"] == "error":
            raise RuntimeError(f"Chirp protocol error {message.get('code')}")


async def utterance(ws, pcm):
    await ws.send(
        json.dumps(
            {
                "type": "start",
                "sample_rate": 16000,
                "encoding": "pcm_s16le",
                "client": "mac",
                "correction": False,
            }
        )
    )
    ready = json.loads(await asyncio.wait_for(ws.recv(), 30))
    if ready.get("type") != "ready":
        raise RuntimeError("Chirp did not acknowledge the start")

    started = time.perf_counter()
    first_audio = None
    max_lag = 0.0
    receiver = asyncio.create_task(receive_final(ws, lambda: first_audio))
    try:
        for offset in range(0, len(pcm), 1600):
            end = min(len(pcm), offset + 1600)
            deadline = started + end / 32000
            await asyncio.sleep(max(0, deadline - time.perf_counter()))
            now = time.perf_counter()
            max_lag = max(max_lag, (now - deadline) * 1000)
            if first_audio is None:
                first_audio = now
            await ws.send(pcm[offset:end])
        stopped = time.perf_counter()
        await ws.send('{"type":"stop"}')
        final, arrived, first_partial = await asyncio.wait_for(receiver, 90)
    finally:
        if not receiver.done():
            receiver.cancel()
            await asyncio.gather(receiver, return_exceptions=True)

    return final["raw"], {
        "stop_to_final_ms": (arrived - stopped) * 1000,
        "first_partial_ms": first_partial,
        "max_pacing_lag_ms": max_lag,
        "server_timing_ms": final["timings_ms"],
        "server_engine": ready["engine"],
    }


async def stream(args, port, token):
    import websockets

    rows = manifest(args)
    timing = socket_ids("stream-subset.txt", rows)
    controls = socket_ids("stream-controls.txt", rows)
    pcm = {cid: audio(args, rows[cid]) for cid in timing + controls}
    tags = identity(args, "stream")
    async with websockets.connect(
        f"ws://127.0.0.1:{port}/v1/stream",
        proxy=None,
        compression=None,
        ping_interval=None,
        additional_headers={"Authorization": f"Bearer {token}"},
    ) as ws:
        warm, _ = await utterance(ws, pcm[timing[0]])
        if not warm.strip():
            raise RuntimeError("Warm-up speech produced no transcript")
        with (args.out / "loopback.jsonl").open("x", buffering=1) as output:
            for ids, repeats, control in (
                (timing, 1 if args.smoke else 3, False),
                (controls, 1, True),
            ):
                for repeat in range(repeats):
                    for cid in ids:
                        pings = []
                        for _ in range(7):
                            started = time.perf_counter()
                            await asyncio.wait_for(await ws.ping(), 10)
                            pings.append((time.perf_counter() - started) * 1000)
                        text, fields = await utterance(ws, pcm[cid])
                        record(
                            output,
                            tags,
                            rows[cid],
                            repeat,
                            text,
                            control=control,
                            rtt_ms=statistics.median(pings),
                            **fields,
                        )


def isolated_stream(args, command, env):
    from chirp_server.config import load_token

    token = load_token(Path(env["HOME"]) / "config")
    with socket.socket() as sock, (args.out / "loopback-server.log").open("x") as log:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        process = subprocess.Popen(
            [*command, "--child", "serve", "--fd", str(sock.fileno())],
            env=env,
            stdout=log,
            stderr=subprocess.STDOUT,
            pass_fds=(sock.fileno(),),
        )
        try:
            request = urllib.request.Request(
                f"http://127.0.0.1:{port}/v1/health", headers={"Authorization": f"Bearer {token}"}
            )
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline and process.poll() is None:
                try:
                    with opener.open(request, timeout=1):
                        break
                except OSError:
                    time.sleep(0.2)
            else:
                raise RuntimeError("Disposable Chirp server failed to become ready")
            asyncio.run(stream(args, port, token))
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", choices=MODELS, required=True)
    parser.add_argument(
        "--model-dir", type=Path, required=True, help="Read-only, pinned model files"
    )
    parser.add_argument("--corpus", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True, help="New results directory")
    parser.add_argument("--machine", default=f"{sys.platform}-{platform.machine()}")
    parser.add_argument("--onnx-threads", type=int, default=4)
    parser.add_argument("--no-stream", action="store_true")
    parser.add_argument("--smoke", action="store_true", help="Check wiring on a subset once")
    parser.add_argument("--child", help=argparse.SUPPRESS)
    parser.add_argument("--fd", type=int, help=argparse.SUPPRESS)
    args = parser.parse_args()
    args.corpus, args.model_dir, args.out = (
        p.resolve() for p in (args.corpus, args.model_dir, args.out)
    )

    if args.child == "serve":
        import uvicorn

        config = uvicorn.Config(
            create_bench_app(args),
            access_log=False,
            proxy_headers=False,
            ws_max_size=999999,
            ws_per_message_deflate=False,
            ws="websockets",
        )
        with socket.socket(fileno=args.fd) as sock:
            uvicorn.Server(config).run(sockets=[sock])
    elif args.child:
        batch(args)
    else:
        args.out.mkdir(parents=True, exist_ok=False)
        command = [sys.executable, str(Path(__file__).resolve()), *sys.argv[1:]]
        with tempfile.TemporaryDirectory(prefix="chirp-stt-bench-") as directory:
            revision = subprocess.run(
                ["git", "rev-parse", "HEAD"],
                cwd=FIXTURES.parents[2],
                check=False,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            ).stdout.strip()
            env = {
                **os.environ,
                "CHIRP_BENCH_REVISION": revision or "unknown",
                "HOME": directory,
                "XDG_CONFIG_HOME": directory,
                "XDG_DATA_HOME": directory,
                "XDG_CACHE_HOME": directory,
                "HF_HUB_OFFLINE": "1",
                "HF_HUB_DISABLE_IMPLICIT_TOKEN": "1",
            }
            for child in ("warm",) if args.smoke else ("warm", "cold-2", "cold-3"):
                subprocess.run([*command, "--child", child], env=env, check=True)
            if not args.no_stream:
                isolated_stream(args, command, env)
        print(f"Results saved in {args.out}")


if __name__ == "__main__":
    main()
