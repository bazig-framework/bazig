import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request


def main():
    binary = sys.argv[1] if len(sys.argv) > 1 else "minio"
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    address = f"127.0.0.1:{port}"
    user, password = secrets.token_hex(10), secrets.token_hex(24)
    with tempfile.TemporaryDirectory() as root:
        data = Path(root) / "data"
        (data / "bazig-test-storage").mkdir(parents=True)
        env = {k: v for k, v in os.environ.items() if not k.startswith("MINIO_")}
        process = subprocess.Popen(
            [binary, "server", "--address", address, str(data)],
            env=dict(env, MINIO_ROOT_USER=user, MINIO_ROOT_PASSWORD=password,
                     MINIO_BROWSER="off", MINIO_UPDATE="off", HOME=root, USERPROFILE=root),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        try:
            local = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            for _ in range(100):
                if process.poll() is not None:
                    raise RuntimeError("MinIO exited before readiness")
                try:
                    with local.open(f"http://{address}/minio/health/ready", timeout=1):
                        break
                except OSError:
                    time.sleep(0.1)
            else:
                raise TimeoutError("MinIO readiness")
            subprocess.run(
                ["zig", "build", "test-storage", "--test-timeout", "30s",
                 "--summary", "all", "-Dlive-minio=true", *sys.argv[2:]],
                env=dict(os.environ, BAZIG_TEST_MINIO_PORT=str(port),
                         BAZIG_TEST_MINIO_USER=user, BAZIG_TEST_MINIO_PASSWORD=password),
                check=True,
            )
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    main()
