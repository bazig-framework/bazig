import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SUFFIX = ".exe" if os.name == "nt" else ""


def start(exe, env):
    p = subprocess.Popen([exe], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return p, p.stdout.readline().strip()


def main():
    with tempfile.TemporaryDirectory() as temp:
        env = dict(os.environ, DB_DATABASE=str(Path(temp) / "j.sqlite"), MEDIA_DIR=str(Path(temp) / "media"),
                   APP_HOST="127.0.0.1", APP_PORT="0", APP_ENV="development", APP_DEBUG="false")
        journal = str(ROOT / "zig-out/bin" / f"bazig-journal{SUFFIX}")
        subprocess.run([journal, "migrate"], env=env, check=True, timeout=60, capture_output=True)
        subprocess.run([journal, "user:create", "checker"], env=env, check=True, timeout=60,
                       input=b"checker passphrase\n", capture_output=True)
        procs = []
        try:
            j, journal_url = start(journal, env)
            procs.append(j)
            s, sse_url = start(str(ROOT / "zig-out/bin" / f"bazig-bench-sse{SUFFIX}"), env)
            procs.append(s)
            return subprocess.run(["node", str(ROOT / "tests/cross_browser.mjs"), journal_url, sse_url, "checker",
                                   "checker passphrase"], timeout=300).returncode
        finally:
            for p in procs:
                p.stdin.close()
                try:
                    p.wait(10)
                except subprocess.TimeoutExpired:
                    p.kill()


if __name__ == "__main__":
    sys.exit(main())
