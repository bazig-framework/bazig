import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time


def main():
    binary = sys.argv[1] if len(sys.argv) > 1 else "redis-server"
    with socket.socket() as a, socket.socket() as b:
        for sock in (a, b):
            sock.bind(("127.0.0.1", 0))
        plain, tls = a.getsockname()[1], b.getsockname()[1]
    password = secrets.token_hex(24)
    with tempfile.TemporaryDirectory() as root:
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-keyout", "key.pem", "-out", "cert.pem", "-days", "1",
             "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1"],
            cwd=root, check=True, stderr=subprocess.DEVNULL,
        )
        config = Path(root) / "redis.conf"
        config.write_text(
            f'bind 127.0.0.1\nport {plain}\ntls-port {tls}\nrequirepass {password}\n'
            'tls-cert-file cert.pem\ntls-key-file key.pem\ntls-ca-cert-file cert.pem\n'
            'tls-auth-clients no\nsave ""\nappendonly no\n',
            encoding="utf-8",
        )
        process = subprocess.Popen(
            [os.path.abspath(binary) if os.path.dirname(binary) else binary, "redis.conf"],
            cwd=root, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        try:
            for _ in range(100):
                if process.poll() is not None:
                    raise RuntimeError("Redis exited before readiness, check TLS support")
                try:
                    with socket.create_connection(("127.0.0.1", plain), 1):
                        break
                except OSError:
                    time.sleep(0.05)
            else:
                raise TimeoutError("Redis readiness")
            extra = sys.argv[2:]
            step = (["bench-redis", "-Doptimize=ReleaseFast"] if "--bench" in extra else
                    ["test-redis", "-Dlive-redis=true", "--test-timeout", "15s", "--summary", "all"])
            subprocess.run(
                ["zig", "build", *step, *[a for a in extra if a != "--bench"]],
                env=dict(os.environ, BAZIG_TEST_REDIS_PORT=str(plain),
                         BAZIG_TEST_REDIS_TLS_PORT=str(tls), BAZIG_TEST_REDIS_PASSWORD=password),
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
