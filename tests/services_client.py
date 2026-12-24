from pathlib import Path
import json
import os
import socket
import subprocess
import tempfile
import unittest

# Fetch rejects a fixed list of ports as unsafe (for example IRC 6665-6669).
BAD_PORTS = {
    1, 7, 9, 11, 13, 15, 17, 19, 20, 21, 22, 23, 25, 37, 42, 43, 53, 69, 77, 79, 87, 95, 101, 102,
    103, 104, 109, 110, 111, 113, 115, 117, 119, 123, 135, 137, 139, 143, 161, 179, 389, 427, 465,
    512, 513, 514, 515, 526, 530, 531, 532, 540, 548, 554, 556, 563, 587, 601, 636, 989, 990, 993,
    995, 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566, 6665, 6666, 6667, 6668,
    6669, 6679, 6697, 10080,
}


def safe_port():
    while True:
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        if port not in BAD_PORTS:
            return port

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin" / ("bazig-services.exe" if os.name == "nt" else "bazig-services")
TSC = Path(os.environ.get("BAZIG_TSC", ROOT / ".zig-cache/typescript/node_modules/typescript/bin/tsc"))
SCRIPT = ROOT / "tests/services_client.mjs"
STRICT = [
    "--strict", "--noEmit", "--target", "es2022", "--module", "esnext", "--moduleResolution", "bundler",
    "--lib", "es2022,dom,dom.iterable", "--noUnusedLocals", "--noUnusedParameters", "--isolatedModules",
    "--verbatimModuleSyntax", "--erasableSyntaxOnly", "--exactOptionalPropertyTypes",
    "--noUncheckedIndexedAccess", "--skipLibCheck",
]


def run_cmd(argv, cwd, timeout=180, env=None):
    result = subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, errors="replace", timeout=timeout)
    if result.returncode != 0:
        raise AssertionError(f"cmd={argv}\n{result.stdout}\n{result.stderr}")
    return result.stdout + result.stderr


class ServicesClient(unittest.TestCase):
    def test_snapshots_typecheck_and_generated_client_journey(self):
        if not EXE.is_file():
            self.fail(f"{EXE} is missing; run zig build first")
        run_cmd(["zig", "build", "services-openapi-check", "services-client-check"], ROOT, timeout=300)
        self.assertTrue(TSC.is_file(), f"Missing TypeScript compiler at {TSC}; install typescript@7.0.2 in .zig-cache/typescript")
        run_cmd(["node", str(TSC), *STRICT, str(ROOT / "examples/services/client.ts")], ROOT)

        token = "0123456789abcdef0123456789abcdef"
        port = safe_port()
        with tempfile.TemporaryDirectory(prefix="bazig services client ") as temp:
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
            )
            run_cmd([str(EXE), "migrate"], temp, env=env)
            run_cmd([str(EXE), "seed"], temp, env=env)
            with subprocess.Popen(
                [str(EXE)], cwd=temp, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, text=True,
            ) as server:
                try:
                    base = server.stdout.readline().strip()
                    self.assertTrue(base.startswith("http://127.0.0.1:"), base)
                    output = run_cmd(["node", str(SCRIPT), base, token], ROOT)
                    result = json.loads(output)
                finally:
                    server.stdin.close()
                    server.wait(timeout=30)
            self.assertEqual(server.returncode, 0)
        self.assertEqual(result["invalid"], [422, "title", "min"])
        self.assertEqual(result["denied"], [401, "Admin token required"])
        self.assertEqual(result["created"], [2, "Generated client article", False, 0, 0])
        self.assertEqual(result["shown"], "Generated client article")
        self.assertEqual(result["missing"], [404, "No such article"])
        self.assertEqual(result["upload"][0], 202)
        self.assertGreater(result["upload"][1], 0)
        self.assertEqual(result["published"], [202, 2])
        self.assertEqual(result["missingPublish"], [404, "No such draft"])
        self.assertEqual(result["uploadMissing"], [404, "No such article"])


if __name__ == "__main__":
    unittest.main()
