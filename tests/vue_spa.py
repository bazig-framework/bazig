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
BROWSER_SCRIPT = ROOT / "tests/vue_spa_browser.mjs"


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


class VueSpaStarter(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="vue-spa-")
        self.addCleanup(temp.cleanup)
        self.cwd = Path(temp.name)

    def cli(self, *args, cwd=None, ok=True, env=None, stdin=None):
        result = subprocess.run(
            [str(CLI), *args],
            cwd=cwd or self.cwd,
            env=env,
            text=True,
            input=stdin,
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

    def test_cli_flag_validation(self):
        self.cli("new", "bad-spa", "--spa", ok=False)
        self.assertFalse((self.cwd / "bad-spa").exists())
        self.cli("new", "bad-ui", "--ui=none", ok=False)
        self.assertFalse((self.cwd / "bad-ui").exists())
        self.cli("new", "bad-preset", "--vue", "--spa", "--ui=fancy", ok=False)
        self.assertFalse((self.cwd / "bad-preset").exists())
        self.cli("new", "bad-mix", "--api", "--vue", "--spa", ok=False)
        self.assertFalse((self.cwd / "bad-mix").exists())

    def test_presets_share_logic_and_pass_zig_checks(self):
        out_default = self.cli("new", "spa-default", "--vue", "--spa")
        self.assertIn("npm ci", out_default)
        self.assertIn("bazig dev", out_default)
        out_none = self.cli("new", "spa-none", "--vue", "--spa", "--ui=none")
        self.assertIn("npm ci", out_none)

        # Refuse overwrite on existing project
        self.cli("new", "spa-default", "--vue", "--spa", ok=False)

        d_app = self.cwd / "spa-default"
        n_app = self.cwd / "spa-none"

        for app in (d_app, n_app):
            for rel in (
                "package.json",
                "package-lock.json",
                "index.html",
                "vite.config.ts",
                "tsconfig.json",
                "src/contracts.zig",
                "resources/css/app.css",
                "resources/lang/en/common.json",
                "resources/lang/fr/common.json",
                "resources/lang/en/validation.json",
                "resources/lang/fr/validation.json",
                "resources/lang/en/server.json",
                "resources/lang/fr/server.json",
                "resources/js/app.ts",
                "resources/js/App.vue",
                "resources/js/router/index.ts",
                "resources/js/generated/api.ts",
                "resources/js/generated/lang.ts",
                "resources/js/composables/useApi.ts",
                "resources/js/composables/useI18n.ts",
                "resources/js/composables/useForm.ts",
                "resources/js/composables/useTasks.ts",
                "resources/js/layouts/AppLayout.vue",
                "resources/js/components/UiButton.vue",
                "resources/js/components/UiCard.vue",
                "resources/js/components/UiInput.vue",
                "resources/js/components/UiAlert.vue",
                "resources/js/components/UiBadge.vue",
                "resources/js/pages/HomePage.vue",
                "resources/js/pages/TasksPage.vue",
                "resources/js/pages/SettingsPage.vue",
                "resources/js/pages/NotFoundPage.vue",
                "resources/js/types/i18n.ts",
                "resources/js/__tests__/app.spec.ts",
            ):
                self.assertTrue((app / rel).is_file(), f"Missing {rel} in {app.name}")

        for shared in (
            "resources/js/composables/useApi.ts",
            "resources/js/composables/useI18n.ts",
            "resources/js/composables/useForm.ts",
            "resources/js/composables/useTasks.ts",
            "resources/js/router/index.ts",
            "resources/js/pages/HomePage.vue",
            "resources/js/pages/TasksPage.vue",
            "resources/js/pages/SettingsPage.vue",
            "resources/js/pages/NotFoundPage.vue",
            "resources/js/generated/api.ts",
            "resources/js/generated/lang.ts",
            "package.json",
            "package-lock.json",
        ):
            self.assertEqual(
                (d_app / shared).read_bytes(),
                (n_app / shared).read_bytes(),
                f"Expected {shared} to be identical across --ui=default and --ui=none",
            )

        self.assertNotEqual(
            (d_app / "resources/css/app.css").read_bytes(),
            (n_app / "resources/css/app.css").read_bytes(),
        )
        self.assertNotEqual(
            (d_app / "resources/js/components/UiButton.vue").read_bytes(),
            (n_app / "resources/js/components/UiButton.vue").read_bytes(),
        )

        # Private server/validation domains must not leak into generated client lang types
        lang_ts = (d_app / "resources/js/generated/lang.ts").read_text(encoding="utf-8")
        self.assertIn('"common.', lang_ts)
        self.assertNotIn('"validation.', lang_ts)
        self.assertNotIn('"server.', lang_ts)

        for app in (d_app, n_app):
            self.cli("lang:check", "--strict", cwd=app)
            self.cli("client:check", cwd=app)
            routes = self.cli("routes", cwd=app)
            self.assertIn("GET\t/api/tasks\tlistTasks", routes)
            self.assertIn("POST\t/api/tasks\tcreateTask", routes)
            self.cli("test", cwd=app)

    def test_frontend_install_typecheck_vitest_release_and_chromium(self):
        installed_modules: Path | None = None
        for preset in ("default", "none"):
            with self.subTest(preset=preset):
                name = f"spa-{preset}"
                self.cli("new", name, "--vue", "--spa", f"--ui={preset}")
                app = self.cwd / name

                ar_dir = app / "resources/lang/ar"
                ar_dir.mkdir(parents=True, exist_ok=True)
                en_common = json.loads((app / "resources/lang/en/common.json").read_text(encoding="utf-8"))
                ar_common = {k: (v if isinstance(v, dict) else f"عربي: {v}") for k, v in en_common.items()}
                ar_common["app.home"] = "الرئيسية"
                ar_common["nav.tasks"] = "المهام"
                ar_common["tasks.title"] = "المهام"
                (ar_dir / "common.json").write_text(json.dumps(ar_common, ensure_ascii=False, indent=2), encoding="utf-8")
                en_val = (app / "resources/lang/en/validation.json").read_text(encoding="utf-8")
                (ar_dir / "validation.json").write_text(en_val, encoding="utf-8")
                en_srv = (app / "resources/lang/en/server.json").read_text(encoding="utf-8")
                (ar_dir / "server.json").write_text(en_srv, encoding="utf-8")

                self.run_cmd(["zig", "build", "lang-types"], cwd=app)
                self.assertIn('"ar"', (app / "resources/js/generated/lang.ts").read_text(encoding="utf-8"))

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
                            vite_base = f"http://127.0.0.1:{vite_port}"
                            self.assertIn(vite_base, ready_line)
                            self.assertIn("proxy ->", ready_line)
                            with urllib.request.urlopen(vite_base + "/", timeout=10) as res:
                                self.assertEqual(res.status, 200)
                                self.assertIn("/resources/js/app.ts", res.read().decode("utf-8"))
                            with urllib.request.urlopen(vite_base + "/api/info", timeout=10) as res:
                                self.assertEqual(res.status, 200)
                                info_json = json.loads(res.read().decode("utf-8"))
                                self.assertEqual(info_json["default_locale"], "en")
                        finally:
                            dev_proc.stdin.close()
                            dev_proc.wait(timeout=30)
                    self.assertEqual(dev_proc.returncode, 0)

                self.cli("build", "--release", "--optimize=debug", cwd=app)
                manifest_path = app / "zig-out/public/build/.vite/manifest.json"
                self.assertTrue(manifest_path.is_file(), "Release build missing Vite manifest")
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

                fr_chunks = [k for k in manifest if k.endswith("fr/common.json")]
                self.assertTrue(fr_chunks, f"Expected lazy fr/common.json chunk in manifest: {list(manifest)}")

                # Verify private server domain never leaked into any built JS file
                for asset in (app / "zig-out/public/build").rglob("*.js"):
                    text = asset.read_text(encoding="utf-8", errors="replace")
                    self.assertNotIn("PRIVATE_SERVER_AUDIT_MARKER", text)

                chromium = find_chromium()
                if chromium is None or not BROWSER_SCRIPT.is_file():
                    self.skipTest("Chromium or browser runner unavailable")

                port = free_port()
                exe = app / "zig-out/bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
                env = dict(os.environ, APP_HOST="127.0.0.1", APP_PORT=str(port), APP_ENV="production")
                with subprocess.Popen(
                    [str(exe)],
                    cwd=app / "zig-out",
                    env=env,
                    # Empty input, as under systemd: the app must keep serving.
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                ) as server:
                    try:
                        base = server.stdout.readline().strip()
                        self.assertEqual(base, f"http://127.0.0.1:{port}")
                        with urllib.request.urlopen(base + "/", timeout=10) as res:
                            self.assertEqual(res.status, 200)
                            html = res.read().decode("utf-8")
                            self.assertIn("/build/assets/", html)
                        self.run_cmd(
                            ["node", str(BROWSER_SCRIPT), base, chromium, preset],
                            cwd=ROOT,
                            timeout=120,
                        )
                    finally:
                        server.terminate()
                        server.wait(timeout=30)
                if os.name != "nt":
                    self.assertEqual(server.returncode, 0)


if __name__ == "__main__":
    unittest.main()
