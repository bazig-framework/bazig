"""Exercise the local bazig-api binary with a fixed loopback workload. Python 3.10+."""
import argparse
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from http.client import HTTPConnection
import json
import math
import multiprocessing
import os
from pathlib import Path
import platform
import re
import socket
import subprocess
import threading
from time import perf_counter_ns


def memory(pid):
    if os.name == "nt":
        command = (f"$p = Get-Process -Id {pid} -ErrorAction Stop; "
                   "$p.WorkingSet64; $p.PeakWorkingSet64")
        values = subprocess.check_output(
            ["powershell.exe", "-NoProfile", "-Command", command], text=True
        )
        return tuple(map(int, values.split()))
    fields = {}
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        key, _, value = line.partition(":")
        if key in ("VmRSS", "VmHWM"):
            fields[key] = int(value.split()[0]) * 1024
    return fields["VmRSS"], fields["VmHWM"]


def check(client, path, expected, *, method="GET", body=None, headers=None, status=200):
    client.request(method, path, body=body, headers=headers or {})
    response = client.getresponse()
    actual = response.read()
    if response.status != status or actual != expected:
        raise RuntimeError(f"{method} {path}: {response.status} {actual[:128]!r}")


def verify(port):
    client = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        check(client, "/", b"Hello from Bazig!")
        check(client, "/hello/Ada?lang=en", b'{"hello":"Ada"}')
        check(client, "/echo", b"received", method="POST", body=b"received")
        check(client, "/stream", b"line 1\nline 2\nline 3\n")
        check(client, "/", b"Maintenance", headers={"X-Demo-Maintenance": "1"}, status=503)
        check(client, "/missing", b"Not Found", status=404)
        check(client, "/", b"Method Not Allowed", method="POST", status=405)
    finally:
        client.close()


def init_client(barrier):
    global ready
    ready = barrier


def pipeline(port, path, expected, count, depth):
    request = (f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
               "Accept-Encoding: identity\r\n\r\n").encode() * depth
    # Match the two example responses exactly, allowing only the request ID to vary.
    framing = f"content-length: {len(expected)}".encode()
    kind = b"text/plain; charset=utf-8" if path == "/" else b"application/json"
    body = expected
    prefix = b"HTTP/1.1 200 OK\r\n" + framing + b"\r\nx-request-id: "
    suffix = b"\r\ncontent-type: " + kind + b"\r\nx-content-type-options: nosniff\r\n\r\n" + body
    replies = re.compile((re.escape(prefix) + b"[0-9]{1,20}" + re.escape(suffix)) * depth)
    lines = (prefix + suffix).count(b"\n") * depth
    limit = (len(prefix) + 20 + len(suffix)) * depth

    with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

        def exchange():
            sock.sendall(request)
            data = bytearray()
            remaining = lines
            while remaining > 0:
                chunk = sock.recv(limit - len(data))
                if not chunk:
                    raise RuntimeError(f"incomplete or oversized replies for {path}")
                data.extend(chunk)
                remaining -= chunk.count(b"\n")
            if not replies.fullmatch(data):
                raise RuntimeError(f"unexpected replies for {path}: {data[:256]!r}")

        for _ in range(1024 // depth):
            exchange()
        ready.wait()
        start = perf_counter_ns()
        samples = []
        for _ in range(count // depth):
            before = perf_counter_ns()
            exchange()
            samples.append(perf_counter_ns() - before)
        return start, perf_counter_ns(), samples


def measure(port, path, expected, count, clients, depth=None):
    if depth:
        ctx = multiprocessing.get_context("spawn")
        with ProcessPoolExecutor(clients, mp_context=ctx, initializer=init_client,
                                 initargs=(ctx.Barrier(clients, timeout=15),)) as pool:
            futures = [pool.submit(pipeline, port, path, expected, count, depth) for _ in range(clients)]
            batches = [f.result() for f in futures]
        elapsed = max(end for _, end, _ in batches) - min(start for start, _, _ in batches)
        return summarize(path, elapsed, [n for _, _, batch in batches for n in batch], depth)

    start = []
    barrier = threading.Barrier(clients, action=lambda: start.append(perf_counter_ns()), timeout=10)

    def run():
        client = HTTPConnection("127.0.0.1", port, timeout=5)
        try:
            for _ in range(10):
                check(client, path, expected)
            original = client.sock
            barrier.wait()
            samples = []
            for _ in range(count):
                before = perf_counter_ns()
                check(client, path, expected)
                samples.append(perf_counter_ns() - before)
            end = perf_counter_ns()
            if client.sock is None or client.sock is not original:
                raise RuntimeError("expected one persistent connection per client")
            return samples, end
        finally:
            client.close()

    with ThreadPoolExecutor(max_workers=clients) as pool:
        futures = [pool.submit(run) for _ in range(clients)]
        batches = [f.result() for f in futures]
    elapsed = max(end for _, end in batches) - start[0]
    return summarize(path, elapsed, [n for batch, _ in batches for n in batch], 1)


def summarize(path, elapsed, samples, depth):
    requests = len(samples) * depth
    prefix = "batch_" if depth > 1 else ""
    ordered = sorted(samples)
    return {
        "path": path, "requests": requests, "elapsed_ns": elapsed,
        "requests_per_second": round(requests * 1e9 / elapsed, 1),
        **{f"{prefix}p{p}_us": round(ordered[math.ceil(p * len(samples) / 100) - 1] / 1000, 1)
           for p in (50, 95, 99)},
    }, samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=250, help="requests per client per endpoint")
    parser.add_argument("--pipeline", type=int, help="use one process per client with 1–64 requests per batch")
    parser.add_argument("--clients", type=int, default=4, help="persistent connections and server workers")
    parser.add_argument("--samples", type=Path, help="save batch metadata and raw latencies")
    args = parser.parse_args()
    if args.count < 1:
        parser.error("--count must be positive")
    if args.pipeline is not None and (not 1 <= args.pipeline <= 64 or args.count % args.pipeline):
        parser.error("--pipeline must be 1–64 and divide --count evenly")
    clients = args.clients
    if not 1 <= clients <= 32:
        parser.error("--clients must be 1–32")
    threaded = platform.system() != "Linux" or os.environ.get("BAZIG_EPOLL_CONNECTIONS") == "0"
    workers = clients + 1 if threaded else clients
    exe = Path(__file__).resolve().parents[1] / "zig-out/bin" / (
        "bazig-api.exe" if os.name == "nt" else "bazig-api")
    env = dict(os.environ, APP_HOST="127.0.0.1", APP_PORT="0",
               BAZIG_WORKERS=str(workers), BAZIG_REQUEST_MS="10000")
    started = perf_counter_ns()
    with subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as child:
        try:
            address = child.stdout.readline().decode().strip()
            startup_ms = (perf_counter_ns() - started) / 1e6
            if not address.startswith("http://127.0.0.1:"):
                raise RuntimeError(f"unexpected local address: {address!r}")
            port = int(address.rsplit(":", 1)[1])
            idle, _ = memory(child.pid)
            verify(port)
            report = {
                "os": platform.platform(), "arch": platform.machine(),
                "cpu": platform.processor(), "python": platform.python_version(),
                "clients": clients, "workers": workers, "executable_bytes": exe.stat().st_size,
                "startup_ms": round(startup_ms, 2), "idle_bytes": idle, "results": [],
            }
            latencies = {}
            if args.pipeline:
                report["pipeline_depth"] = args.pipeline
            for path, expected in [("/", b"Hello from Bazig!"), ("/hello/Ada", b'{"hello":"Ada"}')]:
                result, latencies[path] = measure(port, path, expected, args.count, clients, args.pipeline)
                report["results"].append(result)
            report["final_bytes"], report["peak_bytes"] = memory(child.pid)
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=8)
            except subprocess.TimeoutExpired:
                child.kill()
                raise
        if child.returncode:
            raise RuntimeError(f"server exited with code {child.returncode}")
    if args.samples:
        args.samples.write_text(json.dumps({**report, "samples_ns": latencies}), encoding="utf-8")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
