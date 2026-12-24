"""Needs Docker and `zig` on PATH, on Linux or WSL2."""
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
SHARED = ["test-schema", "test-mapper", "test-factory", "test-auth", "test-cache -Dlive-cache=true",
          "test-queue -Dlive-queue=true", "test-events -Dlive-events=true",
          "test-notifications -Dlive-notifications=true", "test-scheduler -Dlive-scheduler=true"]
MATRIX = {
    "postgres-15": ("postgres:15-alpine", "pg"), "postgres-19": ("postgres:19-alpine", "pg"),
    "mysql-8.4": ("mysql:8.4", "mysql"), "mysql-9": ("mysql:9", "mysql"),
    "mariadb-11.4": ("mariadb:11.4", "mysql"),
    "redis-7": ("redis:7", "redis-server"), "valkey-8": ("valkey/valkey:8", "valkey-server"),
}


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def zig(step, env):
    subprocess.run(["zig", "build", *step.split(), "--test-timeout", "30s"], cwd=ROOT, env=env, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def database(image, kind):
    port, name = free_port(), f"bazig-compat-{os.getpid()}"
    if kind == "pg":
        inner, cfg = 5432, ["-e", "POSTGRES_PASSWORD=ci_password", "-e", "POSTGRES_DB=bazig_test"]
        ready = ["pg_isready", "-U", "postgres", "-d", "bazig_test"]
        url = f"BAZIG_TEST_POSTGRES_URL=postgres://postgres:ci_password@127.0.0.1:{port}/bazig_test?sslmode=disable"
        steps = ["test-postgres", *SHARED]
    else:
        inner = 3306
        pw = "MARIADB_ROOT_PASSWORD" if "mariadb" in image else "MYSQL_ROOT_PASSWORD"
        db = "MARIADB_DATABASE" if "mariadb" in image else "MYSQL_DATABASE"
        cfg = ["-e", f"{pw}=ci_password", "-e", f"{db}=bazig_test"]
        ready = ["mariadb-admin" if "mariadb" in image else "mysqladmin", "ping", "-h", "127.0.0.1", "-pci_password"]
        url = f"BAZIG_TEST_MYSQL_URL=mysql://root:ci_password@127.0.0.1:{port}/bazig_test?sslmode=disable"
        steps = ["test-mysql", *SHARED]
    subprocess.run(["docker", "run", "-d", "--rm", "--name", name, "-p", f"127.0.0.1:{port}:{inner}", *cfg, image],
                   check=True, stdout=subprocess.DEVNULL)
    try:
        # Both servers restart once during initialization, so require three consecutive successes.
        good = 0
        for _ in range(120):
            good = good + 1 if subprocess.run(["docker", "exec", name, *ready], capture_output=True).returncode == 0 else 0
            if good == 3:
                break
            time.sleep(1)
        else:
            raise RuntimeError(f"{image} never became ready")
        key, value = url.split("=", 1)
        env = dict(os.environ, **{key: value})
        for step in steps:
            zig(step, env)
    finally:
        subprocess.run(["docker", "rm", "-f", name], capture_output=True)


def redis(image, binary):
    # tests/redis.py waits 5 seconds for readiness, less than a download takes.
    subprocess.run(["docker", "pull", "-q", image], check=True, stdout=subprocess.DEVNULL)
    with tempfile.TemporaryDirectory() as tmp:
        wrapper = Path(tmp) / "server"
        wrapper.write_text(f'#!/bin/sh\nexec docker run --rm --network host --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" {image} {binary} "$@"\n')
        wrapper.chmod(0o755)
        subprocess.run([sys.executable, ROOT / "tests/redis.py", wrapper], cwd=ROOT, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def main():
    names = sys.argv[1:] or list(MATRIX)
    bad = [n for n in names if n not in MATRIX]
    if bad:
        sys.exit(f"unknown: {bad}; choose from {list(MATRIX)}")
    failed = 0
    for name in names:
        image, kind = MATRIX[name]
        started = time.time()
        try:
            (database if kind in ("pg", "mysql") else redis)(image, kind)
            print(f"PASS {name} ({image}) {time.time() - started:.0f}s", flush=True)
        except (subprocess.CalledProcessError, RuntimeError) as e:
            failed += 1
            print(f"FAIL {name} ({image}): {(getattr(e, 'stderr', None) or e)!s:.1500}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
