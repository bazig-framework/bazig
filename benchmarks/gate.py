"""Linux baseline and 10% regression gate. Python 3.10+.

  python benchmarks/gate.py --record   # write benchmarks/baseline.json
  python benchmarks/gate.py            # fail when p99 latency or memory grows by more than 10%

Run it on WSL2 or Linux against `zig build -Doptimize=fast` (see docs/engineering/benchmarking.md).
"""
import argparse
import json
import os
from pathlib import Path
import platform
import socket
import statistics
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import loopback  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
BASELINE = Path(__file__).with_name("baseline.json")
STREAMS = 256
TOLERANCE = 0.10


def sse_memory():
    exe = ROOT / "zig-out/bin/bazig-bench-sse"
    env = dict(os.environ, APP_HOST="127.0.0.1", APP_PORT="0", BAZIG_STREAMS=str(STREAMS))
    with subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as child:
        socks = []
        try:
            port = int(child.stdout.readline().decode().strip().rsplit(":", 1)[1])
            idle, _ = loopback.memory(child.pid)
            for _ in range(STREAMS):
                s = socket.create_connection(("127.0.0.1", port), timeout=5)
                s.sendall(b"GET /events HTTP/1.1\r\nHost: x\r\nAccept: text/event-stream\r\n\r\n")
                socks.append(s)
            for s in socks:  # every stream must be accepted and ready, not refused with 503
                data = b""
                while b"event: ready" not in data:
                    chunk = s.recv(4096)
                    if not chunk or b" 200 " not in (data + chunk)[:16]:
                        raise RuntimeError(f"stream refused: {(data + chunk)[:64]!r}")
                    data += chunk
            time.sleep(0.5)
            rss, peak = loopback.memory(child.pid)
        finally:
            for s in socks:
                s.close()
            child.stdin.close()
            try:
                child.wait(timeout=8)
            except subprocess.TimeoutExpired:
                child.kill()
                raise
        if child.returncode:
            raise RuntimeError(f"sse server exited with code {child.returncode}")
    return {"idle_bytes": idle, "rss_bytes": rss, "peak_bytes": peak}


def run_once(count):
    out = subprocess.check_output([sys.executable, Path(loopback.__file__), "--count", str(count)], text=True)
    r = json.loads(out)
    return {
        "p99_us": {x["path"]: x["p99_us"] for x in r["results"]},
        "loopback_peak_bytes": r["peak_bytes"],
        "executable_bytes": r["executable_bytes"],
    }, r


def measure(count, runs):
    samples = [run_once(count) for _ in range(runs)]
    paths = samples[0][0]["p99_us"]
    metrics = {
        **{f"p99_us {p}": statistics.median(s[0]["p99_us"][p] for s in samples) for p in paths},
        "loopback_peak_bytes": statistics.median(s[0]["loopback_peak_bytes"] for s in samples),
    }
    sse = [sse_memory() for _ in range(runs)]
    metrics[f"sse_{STREAMS}_rss_bytes"] = statistics.median(s["rss_bytes"] for s in sse)
    metrics[f"sse_{STREAMS}_peak_bytes"] = statistics.median(s["peak_bytes"] for s in sse)
    env = {k: samples[0][1][k] for k in ("os", "arch", "cpu", "python")}
    return metrics, {**env, "runs": runs, "count": count, "streams": STREAMS,
                     "executable_bytes": samples[0][0]["executable_bytes"],
                     "idle_bytes": sse[0]["idle_bytes"]}


def regressions(base, now, tolerance=TOLERANCE):
    return {k: (v, now.get(k)) for k, v in base.items() if now.get(k) is None or now[k] > v * (1 + tolerance)}


def self_check():
    assert not regressions({"a": 100}, {"a": 110})
    assert regressions({"a": 100}, {"a": 111}) == {"a": (100, 111)}
    assert "a" in regressions({"a": 100}, {})


def main():
    self_check()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--record", action="store_true", help="write the baseline instead of checking it")
    p.add_argument("--count", type=int, default=2500, help="requests per client per endpoint")
    p.add_argument("--runs", type=int, default=3, help="repetitions; the median is used")
    args = p.parse_args()
    if platform.system() != "Linux":
        p.error("the baseline is Linux-only; run it on WSL2 or Linux")
    metrics, env = measure(args.count, args.runs)
    if args.record:
        BASELINE.write_text(json.dumps({"environment": env, "metrics": metrics}, indent=2) + "\n")
        print(json.dumps(metrics, indent=2))
        return 0
    base = json.loads(BASELINE.read_text())["metrics"]
    bad = regressions(base, metrics)
    for k, v in metrics.items():
        print(f"{k}: {v} (baseline {base.get(k)}){'  REGRESSED' if k in bad else ''}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
