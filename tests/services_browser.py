from pathlib import Path
import os
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
import vue_spa

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin" / ("bazig-services.exe" if os.name == "nt" else "bazig-services")
SCRIPT = ROOT / "tests/services_browser.mjs"


class ServicesBrowser(unittest.TestCase):
    def test_live_badge_over_redis_and_sse(self):
        if not EXE.is_file():
            self.fail(f"{EXE} is missing; run zig build first")
        chromium = vue_spa.find_chromium()
        if not chromium:
            self.skipTest("Chromium unavailable")
        redis, redis_process, redis_temp = self.start_redis()
        self.addCleanup(self.stop_redis, redis_process, redis_temp)
        port = vue_spa.free_port()
        token = "0123456789abcdef0123456789abcdef"
        with tempfile.TemporaryDirectory(prefix="bazig services browser ") as temp:
            env = dict(
                os.environ,
                DB_DATABASE=str(Path(temp) / "services.sqlite"),
                STORAGE_DIR=str(Path(temp) / "assets"),
                UPLOAD_TMP=str(Path(temp) / "uploads"),
                APP_HOST="127.0.0.1",
                APP_PORT=str(port),
                APP_ENV="development",
                APP_DEBUG="false",
                ADMIN_TOKEN=token,
                REDIS_HOST=redis["host"],
                REDIS_PORT=str(redis["port"]),
                CHROME_PATH=chromium,
            )
            if redis["password"]:
                env["REDIS_PASSWORD"] = redis["password"]
            else:
                env.pop("REDIS_PASSWORD", None)
            for cmd in (["migrate"], ["seed"]):
                res = subprocess.run([str(EXE), *cmd], cwd=temp, env=env, text=True, capture_output=True, timeout=60)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            with subprocess.Popen(
                [str(EXE)], cwd=temp, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, text=True, errors="replace",
            ) as server:
                try:
                    base = server.stdout.readline().strip()
                    self.assertEqual(base, f"http://127.0.0.1:{port}")
                    result = subprocess.run(
                        ["node", str(SCRIPT), base, token, str(EXE)], env=env, text=True,
                        capture_output=True, timeout=90,
                    )
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                finally:
                    server.stdin.close()
                    try:
                        server.wait(timeout=30)
                    except subprocess.TimeoutExpired:
                        server.kill()
                        raise

    def start_redis(self):
        port = os.environ.get("BAZIG_TEST_REDIS_PORT")
        if port:
            return {
                "host": os.environ.get("BAZIG_TEST_REDIS_HOST", "127.0.0.1"),
                "port": int(port),
                "password": os.environ.get("BAZIG_TEST_REDIS_PASSWORD", ""),
            }, None, None
        binary = os.environ.get("BAZIG_REDIS_SERVER") or shutil.which("redis-server")
        if not binary:
            self.skipTest("Set BAZIG_TEST_REDIS_PORT or provide redis-server")
        port = vue_spa.free_port()
        password = secrets.token_hex(16)
        temp = tempfile.TemporaryDirectory(prefix="bazig redis ")
        self.addCleanup(temp.cleanup)
        config = Path(temp.name) / "redis.conf"
        config.write_text(
            f"bind 127.0.0.1\nport {port}\nrequirepass {password}\n"
            'save ""\nappendonly no\n',
            encoding="utf-8",
        )
        process = subprocess.Popen([binary, str(config)], cwd=temp.name,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(100):
                if process.poll() is not None:
                    raise RuntimeError("redis-server exited before readiness")
                try:
                    with socket.create_connection(("127.0.0.1", port), 1):
                        break
                except OSError:
                    time.sleep(0.05)
            else:
                raise TimeoutError("redis-server readiness")
        except Exception:
            self.stop_redis(process, temp)
            raise
        return {"host": "127.0.0.1", "port": port, "password": password}, process, temp

    def stop_redis(self, process, temp):
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    unittest.main()
