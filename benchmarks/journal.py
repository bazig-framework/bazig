"""Measure Bazig Journal's public pages against a seeded database. Python 3.10+.

Build first, for example `zig build -Doptimize=ReleaseSafe`. The script migrates a temporary
database with the installed binary, inserts published articles with Python's sqlite3 module
(the schema's triggers index them for search), starts the server with four workers and times
four persistent clients per page type.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import json
import math
import os
from pathlib import Path
import platform
import sqlite3
import subprocess
import sys
import tempfile
import threading
from time import perf_counter_ns

sys.path.insert(0, str(Path(__file__).resolve().parent))
from loopback import memory  # noqa: E402

WORDS = ("garden river archive signal harvest lantern meadow harbor quartz summit "
         "violet ember canyon orbit pepper willow marble falcon cedar tide").split()
TOPICS = 5


def seed(path, articles):
    db = sqlite3.connect(path)
    with db:
        db.executemany("INSERT INTO categories(name, slug) VALUES(?, ?)",
                       [(f"Topic {k}", f"topic-{k}") for k in range(TOPICS)])
        rows = []
        for i in range(articles):
            words = [WORDS[(i * 7 + n * 3) % len(WORDS)] for n in range(220)]
            text = " ".join(words)
            html = "".join(f"<p>{' '.join(words[n:n + 44])}</p>" for n in range(0, 220, 44))
            rows.append((f"article-{i}", f"Article {i} about {WORDS[i % len(WORDS)]}", f"Summary {i}: {text[:120]}",
                         html, text, 1 + i % TOPICS, 1_700_000_000 + i))
        db.executemany(
            "INSERT INTO articles(slug, title, summary, body_html, body_text, category_id, status, published_at, created_at, updated_at) "
            "VALUES(?, ?, ?, ?, ?, ?, 'published', ?, 1700000000, 1700000000)", rows)
    db.close()


def get(client, path):
    client.request("GET", path)
    response = client.getresponse()
    body = response.read()
    if response.status != 200 or not body.endswith(b"</html>\n"):
        raise RuntimeError(f"GET {path}: {response.status} {body[:120]!r}")


def measure(port, name, paths, count, clients):
    start = []
    barrier = threading.Barrier(clients, action=lambda: start.append(perf_counter_ns()), timeout=10)

    def run(offset):
        client = HTTPConnection("127.0.0.1", port, timeout=10)
        try:
            for n in range(10):
                get(client, paths[(offset + n) % len(paths)])
            original = client.sock
            barrier.wait()
            samples = []
            for n in range(count):
                before = perf_counter_ns()
                get(client, paths[(offset * 97 + n) % len(paths)])
                samples.append(perf_counter_ns() - before)
            end = perf_counter_ns()
            if client.sock is None or client.sock is not original:
                raise RuntimeError("expected one persistent connection per client")
            return samples, end
        finally:
            client.close()

    with ThreadPoolExecutor(max_workers=clients) as pool:
        batches = [f.result() for f in [pool.submit(run, c) for c in range(clients)]]
    elapsed = max(end for _, end in batches) - start[0]
    ordered = sorted(n for batch, _ in batches for n in batch)
    return {
        "page": name, "requests": len(ordered), "elapsed_ns": elapsed,
        "requests_per_second": round(len(ordered) * 1e9 / elapsed, 1),
        **{f"p{p}_us": round(ordered[math.ceil(p * len(ordered) / 100) - 1] / 1000, 1) for p in (50, 95, 99)},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=500, help="requests per client per page type")
    parser.add_argument("--articles", type=int, default=1000)
    parser.add_argument("--mode", default="ReleaseSafe", help="label for the optimization mode of the build")
    args = parser.parse_args()
    clients = 4
    threaded = platform.system() != "Linux" or os.environ.get("BAZIG_EPOLL_CONNECTIONS") == "0"
    workers = clients + 1 if threaded else clients
    exe = Path(__file__).resolve().parents[1] / "zig-out/bin" / ("bazig-journal.exe" if os.name == "nt" else "bazig-journal")
    with tempfile.TemporaryDirectory(prefix="bazig journal bench ") as temp:
        database = Path(temp) / "journal.sqlite"
        env = dict(os.environ, DB_DATABASE=str(database), MEDIA_DIR=str(Path(temp) / "media"), APP_HOST="127.0.0.1",
                   APP_PORT="0", APP_ENV="development", APP_DEBUG="false", BAZIG_WORKERS=str(workers))
        subprocess.run([exe, "migrate"], env=env, check=True, capture_output=True, timeout=60)
        seed(database, args.articles)
        started = perf_counter_ns()
        with subprocess.Popen([exe], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as child:
            try:
                address = child.stdout.readline().decode().strip()
                startup_ms = (perf_counter_ns() - started) / 1e6
                port = int(address.rsplit(":", 1)[1])
                idle, _ = memory(child.pid)
                pages = {
                    "home": ["/"] + [f"/?page={n}" for n in range(2, 11)],
                    "article": [f"/articles/article-{i}" for i in range(0, args.articles, 7)],
                    "category": [f"/categories/topic-{k}" for k in range(TOPICS)],
                    "search_broad": [f"/search?q={word}" for word in WORDS],
                    "search_selective": [f"/search?q=summary+{i}" for i in range(0, args.articles, 37)],
                }
                report = {
                    "os": platform.platform(), "arch": platform.machine(), "cpu": platform.processor(),
                    "python": platform.python_version(), "mode": args.mode, "articles": args.articles,
                    "clients": clients, "workers": workers, "executable_bytes": exe.stat().st_size,
                    "database_bytes": database.stat().st_size, "startup_ms": round(startup_ms, 2),
                    "idle_bytes": idle, "results": [],
                }
                for name, paths in pages.items():
                    report["results"].append(measure(port, name, paths, args.count, clients))
                report["final_bytes"], report["peak_bytes"] = memory(child.pid)
            finally:
                child.stdin.close()
                child.wait(timeout=10)
        if child.returncode:
            raise RuntimeError(f"server exited with code {child.returncode}")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
