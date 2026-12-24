"""Check HttpArena's HTTP/1.1 baseline mix locally. This is a client-limited smoke test."""
import argparse
import asyncio
import json
import os
from pathlib import Path
from time import perf_counter_ns


CASES = (
    (b"GET /baseline11?a=13&b=42 HTTP/1.1\r\nHost: localhost\r\n\r\n", b"55"),
    (b"POST /baseline11?b=9&a=17 HTTP/1.1\r\nHost: localhost\r\n"
     b"Content-Type: text/plain\r\nContent-Length: 2\r\n\r\n20", b"46"),
    (b"POST /baseline11?a=8&b=91 HTTP/1.1\r\nHost: localhost\r\n"
     b"Content-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n1\r\n3\r\n1\r\n4\r\n0\r\n\r\n", b"133"),
)


async def exercise(reader, writer, offset, count):
    for i in range(count):
        request, expected = CASES[(offset + i) % len(CASES)]
        writer.write(request)
        await writer.drain()
        head = await reader.readuntil(b"\r\n\r\n")
        if not head.startswith(b"HTTP/1.1 200 OK\r\n") or (
            b"\r\ncontent-length: %d\r\n" % len(expected) not in head.lower()
        ):
            raise RuntimeError(f"unexpected response: {head[:256]!r}")
        body = await reader.readexactly(len(expected))
        if body != expected:
            raise RuntimeError(f"expected {expected!r}, got {body!r}")


async def measure(port, clients, count):
    connections = []

    async def warm():
        reader, writer = await asyncio.open_connection("127.0.0.1", port, limit=8192)
        connections.append((reader, writer))
        await exercise(reader, writer, 0, len(CASES))

    try:
        for start in range(0, clients, 128):
            batch = min(128, clients - start)
            await asyncio.wait_for(asyncio.gather(*(warm() for _ in range(batch))), 10)
        start = perf_counter_ns()
        await asyncio.wait_for(asyncio.gather(*(
            exercise(reader, writer, i, count) for i, (reader, writer) in enumerate(connections)
        )), 120)
        return perf_counter_ns() - start
    finally:
        for _, writer in connections:
            writer.close()


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clients", type=int, default=4)
    parser.add_argument("--count", type=int, default=60, help="requests per connection")
    args = parser.parse_args()
    if not 1 <= args.clients <= 4096 or args.count < 1:
        parser.error("expected 1 to 4096 clients and a positive request count")
    exe = Path(__file__).resolve().parents[1] / "zig-out/bin" / (
        "bazig-bench-arena.exe" if os.name == "nt" else "bazig-bench-arena")
    env = dict(os.environ, APP_HOST="127.0.0.1", APP_PORT="0")
    child = await asyncio.create_subprocess_exec(exe, stdin=asyncio.subprocess.PIPE,
                                                 stdout=asyncio.subprocess.PIPE, env=env)
    try:
        address = await asyncio.wait_for(child.stdout.readline(), 10)
        if not address.startswith(b"http://127.0.0.1:"):
            raise RuntimeError(f"unexpected address: {address!r}")
        port = int(address.rsplit(b":", 1)[1])
        elapsed = await measure(port, args.clients, args.count)
    finally:
        child.stdin.close()
        try:
            await asyncio.wait_for(child.wait(), 10)
        except asyncio.TimeoutError:
            child.kill()
            await child.wait()
            raise
    if child.returncode:
        raise RuntimeError(f"server exited with code {child.returncode}")
    total = args.clients * args.count
    print(json.dumps({"clients": args.clients, "requests": total, "elapsed_ns": elapsed,
                      "requests_per_second": round(total * 1e9 / elapsed, 1)}))


if __name__ == "__main__":
    asyncio.run(main())
