from pathlib import Path
import json
import os
import shutil
import socket
import subprocess
import tempfile
import unittest
import urllib.request


ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "zig-out/bin" / ("bazig.exe" if os.name == "nt" else "bazig")
NPM = "npm.cmd" if os.name == "nt" else "npm"
BROWSER_SCRIPT = ROOT / "tests/inertia_browser.mjs"


def find_chromium() -> str | None:
    env_path = os.environ.get("BAZIG_CHROMIUM")
    if env_path and Path(env_path).is_file():
        return env_path
    candidates = [
        r"C:\Program Files\Google\Chrome\Application\chrome.exe",
        r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
        r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
        r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
        "/usr/bin/chromium",
        "/usr/bin/chromium-browser",
        "/usr/bin/google-chrome",
    ]
    for candidate in candidates:
        if Path(candidate).is_file():
            return candidate
    return None


def free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class InertiaVueStarter(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="vue-inertia-")
        self.addCleanup(temp.cleanup)
        self.cwd = Path(temp.name)

    def cli(self, *args, cwd=None, ok=True, env=None):
        result = subprocess.run(
            [str(CLI), *args],
            cwd=cwd or self.cwd,
            env=env,
            text=True,
            capture_output=True,
            timeout=180,
            errors="replace",
        )
        self.assertEqual(result.returncode == 0, ok, f"cmd={args}\n{result.stdout}\n{result.stderr}")
        return result.stdout + result.stderr

    def run_cmd(self, argv, cwd, env=None, timeout=300):
        result = subprocess.run(
            argv,
            cwd=cwd,
            env=env,
            text=True,
            capture_output=True,
            timeout=timeout,
            errors="replace",
        )
        self.assertEqual(result.returncode == 0, True, f"cmd={argv}\n{result.stdout}\n{result.stderr}")
        return result.stdout + result.stderr

    def test_presets_page_types_and_zig_checks(self):
        out_default = self.cli("new", "vue-default", "--vue")
        self.assertIn("npm ci", out_default)
        self.assertIn("bazig dev", out_default)
        self.cli("new", "vue-none", "--vue", "--ui=none")
        self.cli("new", "vue-default", "--vue", ok=False)

        d_app = self.cwd / "vue-default"
        n_app = self.cwd / "vue-none"

        for app in (d_app, n_app):
            self.assertFalse((app / "index.html").exists())
            for rel in (
                "package.json",
                "package-lock.json",
                "vite.config.ts",
                "tsconfig.json",
                "src/pages.zig",
                "src/app.zig",
                "src/main.zig",
                "resources/css/app.css",
                "resources/js/app.ts",
                "resources/js/generated/pages.ts",
                "resources/js/generated/lang.ts",
                "resources/js/composables/useI18n.ts",
                "resources/js/composables/useShared.ts",
                "resources/js/composables/useTaskActions.ts",
                "resources/js/layouts/AppLayout.vue",
                "resources/js/pages/Home.vue",
                "resources/js/pages/Tasks.vue",
                "resources/js/pages/Settings.vue",
                "resources/js/__tests__/app.spec.ts",
            ):
                self.assertTrue((app / rel).is_file(), f"Missing {rel} in {app.name}")

        for shared in (
            "resources/js/composables/useI18n.ts",
            "resources/js/composables/useShared.ts",
            "resources/js/composables/useTaskActions.ts",
            "resources/js/pages/Home.vue",
            "resources/js/pages/Tasks.vue",
            "resources/js/pages/Settings.vue",
            "resources/js/generated/pages.ts",
            "resources/js/generated/lang.ts",
            "package.json",
            "package-lock.json",
        ):
            self.assertEqual((d_app / shared).read_bytes(), (n_app / shared).read_bytes(), shared)

        self.assertNotEqual((d_app / "resources/css/app.css").read_bytes(), (n_app / "resources/css/app.css").read_bytes())
        self.assertNotEqual((d_app / "resources/js/components/UiButton.vue").read_bytes(), (n_app / "resources/js/components/UiButton.vue").read_bytes())

        original_pages = (d_app / "resources/js/generated/pages.ts").read_bytes()
        original_lang = (d_app / "resources/js/generated/lang.ts").read_bytes()
        self.assertIn(b"export interface HomeProps", original_pages)
        self.assertIn(b"export interface TasksProps", original_pages)
        self.assertIn(b"export interface SharedProps", original_pages)
        self.assertNotIn(b'"validation.', original_lang)
        self.assertNotIn(b'"server.', original_lang)

        self.run_cmd(["zig", "build", "types"], cwd=d_app)
        self.assertEqual(original_pages, (d_app / "resources/js/generated/pages.ts").read_bytes())
        self.assertEqual(original_lang, (d_app / "resources/js/generated/lang.ts").read_bytes())

        for app in (d_app, n_app):
            self.cli("lang:check", "--strict", cwd=app)
            routes = self.cli("routes", cwd=app)
            self.assertIn("GET\t/\thome", routes)
            self.assertIn("GET\t/tasks\ttasks.index", routes)
            self.assertIn("POST\t/tasks\ttasks.store", routes)
            self.cli("test", cwd=app)

    def test_frontend_install_typecheck_vitest_dev_release_and_chromium(self):
        installed_modules: Path | None = None
        for preset in ("default", "none"):
            with self.subTest(preset=preset):
                name = f"inertia-{preset}"
                self.cli("new", name, "--vue", f"--ui={preset}")
                app = self.cwd / name

                ar_dir = app / "resources/lang/ar"
                ar_dir.mkdir(parents=True, exist_ok=True)
                en_common = json.loads((app / "resources/lang/en/common.json").read_text(encoding="utf-8"))
                ar_common = {k: (v if isinstance(v, dict) else f"عربي: {v}") for k, v in en_common.items()}
                ar_common["settings.title"] = "الإعدادات"
                (ar_dir / "common.json").write_text(json.dumps(ar_common, ensure_ascii=False, indent=2), encoding="utf-8")
                (ar_dir / "validation.json").write_text((app / "resources/lang/en/validation.json").read_text(encoding="utf-8"), encoding="utf-8")
                (ar_dir / "server.json").write_text((app / "resources/lang/en/server.json").read_text(encoding="utf-8"), encoding="utf-8")
                self.run_cmd(["zig", "build", "types"], cwd=app)

                if installed_modules is None:
                    self.run_cmd([NPM, "ci", "--no-audit", "--no-fund"], cwd=app, timeout=300)
                    installed_modules = app / "node_modules"
                else:
                    shutil.copytree(installed_modules, app / "node_modules", symlinks=True)

                self.run_cmd([NPM, "run", "typecheck"], cwd=app, timeout=180)
                vitest_out = self.run_cmd([NPM, "test"], cwd=app, timeout=180)
                self.assertIn("passed", vitest_out.lower())

                if preset == "default":
                    vite_port = free_port()
                    dev_env = dict(os.environ, APP_HOST="127.0.0.1", APP_PORT="0")
                    with subprocess.Popen(
                        [str(CLI), "dev", f"--vite-port={vite_port}"],
                        cwd=app,
                        env=dev_env,
                        stdin=subprocess.PIPE,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        text=True,
                        errors="replace",
                    ) as dev_proc:
                        try:
                            ready_line = ""
                            while True:
                                line = dev_proc.stdout.readline()
                                if not line:
                                    self.fail("bazig dev exited before becoming ready")
                                if "bazig: ready at " in line:
                                    ready_line = line.strip()
                                    break
                            self.assertIn(f"(vite http://127.0.0.1:{vite_port})", ready_line)
                            backend_base = ready_line.split("bazig: ready at ", 1)[1].split(" ", 1)[0]
                            with urllib.request.urlopen(backend_base + "/", timeout=10) as res:
                                self.assertEqual(res.status, 200)
                                html = res.read().decode("utf-8")
                                self.assertIn(f"http://127.0.0.1:{vite_port}/@vite/client", html)
                                self.assertIn("data-page=\"", html)
                        finally:
                            dev_proc.stdin.close()
                            dev_proc.wait(timeout=30)
                    self.assertEqual(dev_proc.returncode, 0)

                self.cli("build", "--release", "--optimize=debug", cwd=app)
                manifest_path = app / "zig-out/public/build/.vite/manifest.json"
                self.assertTrue(manifest_path.is_file(), "Release build missing Vite manifest")
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                self.assertTrue(any(k.endswith("fr/common.json") for k in manifest), f"Missing lazy fr chunk: {list(manifest)}")
                for asset in (app / "zig-out/public/build").rglob("*.js"):
                    self.assertNotIn("PRIVATE_SERVER_AUDIT_MARKER", asset.read_text(encoding="utf-8", errors="replace"))

                chromium = find_chromium()
                if chromium is None or not BROWSER_SCRIPT.is_file():
                    self.skipTest("Chromium or browser runner unavailable")

                port = free_port()
                exe = app / "zig-out/bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
                self.run_cmd(
                    ["node", str(BROWSER_SCRIPT), str(exe), str(app / "zig-out"), str(port), chromium, preset],
                    cwd=ROOT,
                    timeout=120,
                )


if __name__ == "__main__":
    unittest.main()
