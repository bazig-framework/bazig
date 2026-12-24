"""Runs npm ci, strict type checks, Vitest and the Vite production build for the example, starts
`bazig-fullstack` against temporary SQLite storage and drives Chromium through registration,
verification, sign-in, French/English switching, localized validation, generated-client CRUD,
ownership-denied controls, notification delivery and inbox state.
"""
from pathlib import Path
import http.cookiejar
import json
import os
import re
import socket
import subprocess
import tempfile
import unittest
import urllib.parse
import urllib.request

import vue_spa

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
EXE = ROOT / "zig-out/bin" / ("bazig-fullstack.exe" if os.name == "nt" else "bazig-fullstack")
FRONTEND = ROOT / "examples/fullstack"
BROWSER_SCRIPT = ROOT / "tests/fullstack_browser.mjs"
CLIENT_SCRIPT = ROOT / "tests/fullstack_client.mjs"
NPM = vue_spa.NPM


def run_cmd(argv, cwd, timeout=300, env=None):
    result = subprocess.run(argv, cwd=cwd, env=env, text=True, capture_output=True, errors="replace", timeout=timeout)
    if result.returncode != 0:
        raise AssertionError(f"cmd={argv}\n{result.stdout}\n{result.stderr}")
    return result.stdout + result.stderr


class Fullstack(unittest.TestCase):
    built = False

    @classmethod
    def build_frontend(cls):
        if cls.built:
            return
        if not (FRONTEND / "package-lock.json").is_file():
            raise AssertionError("examples/fullstack/package-lock.json is missing")
        run_cmd([NPM, "ci", "--no-audit", "--no-fund"], FRONTEND)
        run_cmd([NPM, "run", "typecheck"], FRONTEND, timeout=180)
        tests = run_cmd([NPM, "test"], FRONTEND, timeout=180)
        if "passed" not in tests.lower():
            raise AssertionError(f"Vitest did not report passing tests:\n{tests}")
        run_cmd([NPM, "run", "build"], FRONTEND, timeout=180)
        cls.built = True

    def test_frontend_checks_generated_outputs_and_build(self):
        run_cmd(["zig", "build", "fullstack-openapi-check", "fullstack-client-check"], ROOT, timeout=300)
        self.build_frontend()
        manifest_path = FRONTEND / "public/build/.vite/manifest.json"
        self.assertTrue(manifest_path.is_file(), "Vite build missing .vite/manifest.json")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertIn("resources/js/app.ts", manifest, f"Unexpected manifest keys: {list(manifest)}")
        entry = manifest["resources/js/app.ts"]
        built = FRONTEND / "public/build" / entry["file"]
        self.assertTrue(built.is_file(), f"Missing built entry {built}")
        for asset in (FRONTEND / "public/build").rglob("*.js"):
            text = asset.read_text(encoding="utf-8", errors="replace")
            self.assertNotIn("server.account.invalid_login", text)

    def test_browser_journey_and_generated_client(self):
        self.build_frontend()
        chromium = vue_spa.find_chromium()
        if chromium is None:
            self.skipTest("Chromium unavailable")
        if not EXE.is_file():
            self.fail(f"{EXE} is missing; run zig build first")
        with tempfile.TemporaryDirectory(prefix="bazig fullstack ") as temp:
            log_path = Path(temp) / "server.log"
            env = dict(
                os.environ,
                APP_HOST="127.0.0.1",
                APP_PORT=str(safe_port()),
                APP_ENV="development",
                APP_DEBUG="false",
                DB_DATABASE=str(Path(temp) / "fullstack.sqlite"),
                APP_URL="http://127.0.0.1",
                SESSION_SECURE_COOKIE="false",
                MAIL_FROM_ADDRESS="fullstack@example.test",
            )
            run_cmd([str(EXE), "migrate"], FRONTEND, env=env)
            with log_path.open("w", encoding="utf-8") as log, subprocess.Popen(
                [str(EXE)], cwd=FRONTEND, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=log, text=True,
            ) as server:
                try:
                    base = server.stdout.readline().strip()
                    self.assertEqual(base, f"http://127.0.0.1:{env['APP_PORT']}")
                    output = run_cmd(["node", str(BROWSER_SCRIPT), base, chromium, str(log_path)], ROOT, timeout=240)
                    self.assertIn("fullstack browser verified", output)

                    jar = http.cookiejar.CookieJar()
                    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
                    with opener.open(base + "/login", timeout=10) as response:
                        html = response.read().decode("utf-8")
                    match = re.search(r'"csrf":"([0-9a-f]{64})"', html)
                    self.assertIsNotNone(match, html[:500])
                    csrf = match.group(1)
                    body = urllib.parse.urlencode({
                        "_csrf": csrf, "email": "alice@example.test", "password": "a long browser passphrase",
                    }).encode()
                    request = urllib.request.Request(base + "/login", data=body, headers={
                        "Content-Type": "application/x-www-form-urlencoded",
                    })
                    with opener.open(request, timeout=10) as response:
                        self.assertEqual(response.status, 200)
                        html = response.read().decode("utf-8")
                    csrf = re.search(r'"csrf":"([0-9a-f]{64})"', html).group(1)
                    session = next(cookie.value for cookie in jar if cookie.name == "bazig_session")
                    result = json.loads(run_cmd(
                        ["node", str(CLIENT_SCRIPT), base, f"bazig_session={session}", csrf], ROOT, timeout=120,
                    ))
                    self.assertEqual(result["invalid"], [422, "title", "min"])
                    self.assertEqual(result["created"], [201, "Generated project", False, True])
                    self.assertEqual(result["shown"], [200, "Generated project"])
                    self.assertEqual(result["updated"], [200, "Generated project edited"])
                    self.assertEqual(result["published"], [200, True])
                    self.assertEqual(result["listed"], True)
                    self.assertEqual(result["unpublished"], [200, False])
                    self.assertEqual(result["deleted"], [204])
                    self.assertEqual(result["missing"], [404, "Project not found."])
                    self.assertEqual(result["denied"], [401, "Sign in to continue."])
                finally:
                    server.stdin.close()
                    server.wait(timeout=30)
            self.assertEqual(server.returncode, 0, server.returncode)


if __name__ == "__main__":
    unittest.main()
