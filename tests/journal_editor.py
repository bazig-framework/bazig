from pathlib import Path
import json
import os
import subprocess
import tempfile
import unittest

import vue_spa

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin" / ("bazig-journal.exe" if os.name == "nt" else "bazig-journal")
FRONTEND = ROOT / "examples/journal"
BROWSER_SCRIPT = ROOT / "tests/journal_editor_browser.mjs"
NPM = vue_spa.NPM


def run_cmd(argv, cwd, timeout=300, input_bytes=None, env=None):
    result = subprocess.run(
        argv,
        cwd=cwd,
        env=env,
        input=input_bytes,
        text=input_bytes is None,
        capture_output=True,
        timeout=timeout,
        errors=None if input_bytes is not None else "replace",
    )
    if result.returncode != 0:
        stdout = result.stdout if isinstance(result.stdout, bytes) else result.stdout.encode()
        stderr = result.stderr if isinstance(result.stderr, bytes) else result.stderr.encode()
        raise AssertionError(f"cmd={argv}\n{stdout.decode(errors='replace')}\n{stderr.decode(errors='replace')}")
    if input_bytes is not None:
        return ""
    return result.stdout + result.stderr


class JournalEditor(unittest.TestCase):
    built = False

    @classmethod
    def build_frontend(cls):
        if cls.built:
            return
        if not (FRONTEND / "package-lock.json").is_file():
            raise AssertionError("examples/journal/package-lock.json is missing")
        run_cmd([NPM, "ci", "--no-audit", "--no-fund"], FRONTEND)
        run_cmd([NPM, "run", "typecheck"], FRONTEND, timeout=180)
        tests = run_cmd([NPM, "test"], FRONTEND, timeout=180)
        if "passed" not in tests.lower():
            raise AssertionError(f"Vitest did not report passing tests:\n{tests}")
        run_cmd([NPM, "run", "build"], FRONTEND, timeout=180)
        cls.built = True

    def test_frontend_package_typecheck_tests_and_build(self):
        self.build_frontend()
        manifest_path = FRONTEND / "public/build/.vite/manifest.json"
        self.assertTrue(manifest_path.is_file(), "Vite build missing .vite/manifest.json")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertIn("resources/js/editor.ts", manifest, f"Unexpected manifest keys: {list(manifest)}")
        entry = manifest["resources/js/editor.ts"]
        self.assertIn("file", entry)
        built = FRONTEND / "public/build" / entry["file"]
        self.assertTrue(built.is_file(), f"Missing built entry {built}")
        self.assertGreater(built.stat().st_size, 1000)
        for chunk in entry.get("dynamicImports", []):
            self.assertIn(chunk, manifest)

    def test_browser_editor_journey(self):
        self.build_frontend()
        chromium = vue_spa.find_chromium()
        if chromium is None:
            self.skipTest("Chromium unavailable")
        if not EXE.is_file():
            self.fail(f"{EXE} is not built; run zig build first")
        with tempfile.TemporaryDirectory(prefix="bazig journal editor ") as temp:
            env = dict(
                os.environ,
                APP_HOST="127.0.0.1",
                APP_PORT=str(vue_spa.free_port()),
                APP_ENV="development",
                APP_DEBUG="false",
                DB_DATABASE=str(Path(temp) / "journal.sqlite"),
                MEDIA_DIR=str(Path(temp) / "media"),
                JOURNAL_ASSETS_DIR="public/build",
            )
            run_cmd([str(EXE), "migrate"], FRONTEND, env=env)
            run_cmd([str(EXE), "user:create", "checker"], FRONTEND, env=env, input_bytes=b"checker passphrase\n")
            with subprocess.Popen(
                [str(EXE)],
                cwd=FRONTEND,
                env=env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
            ) as server:
                try:
                    base = server.stdout.readline().strip()
                    self.assertEqual(base, f"http://127.0.0.1:{env['APP_PORT']}")
                    output = run_cmd(["node", str(BROWSER_SCRIPT), base, chromium], ROOT, timeout=180)
                    self.assertIn("journal editor verified", output)
                finally:
                    server.stdin.close()
                    server.wait(timeout=30)
            self.assertEqual(server.returncode, 0, server.returncode)


if __name__ == "__main__":
    unittest.main()
