from pathlib import Path
import http.cookiejar
import json
import os
import queue
import re
import shutil
import socket
import threading
import time
import urllib.parse
import urllib.request
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "zig-out/bin" / ("bazig.exe" if os.name == "nt" else "bazig")


def live_env():
    env = dict(os.environ)
    dotenv = ROOT.parent / ".env"
    if dotenv.is_file():
        for line in dotenv.read_text().splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                key, value = line.split("=", 1)
                env.setdefault(key.strip(), value.strip())
    return env


def check_runs_without_stdin(exe, cwd):
    """Under systemd standard input is empty: a production app must keep serving until it is told to stop."""
    env = dict(os.environ, APP_ENV="production", APP_HOST="127.0.0.1", APP_PORT="0")
    with subprocess.Popen([str(exe)], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as server:
        try:
            base = server.stdout.readline().strip()
            try:
                raise AssertionError(f"exited with {server.wait(timeout=1)}")
            except subprocess.TimeoutExpired:
                pass
            with urllib.request.urlopen(base + "/", timeout=10) as response:
                assert response.status == 200, response.status
        finally:
            server.terminate()
            server.wait(timeout=30)
    if os.name != "nt":
        assert server.returncode == 0, server.returncode


class Projects(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=ROOT.parent, prefix="bazig tests ")
        self.addCleanup(temp.cleanup)
        self.cwd = Path(temp.name)

    def cli(self, *args, ok=True, stdin=None, env=None):
        result = subprocess.run([CLI, *args], cwd=self.cwd, text=True, input=stdin,
                                capture_output=True, timeout=180, env=env)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result.stdout

    def test_scaffolding(self):
        self.assertEqual("Bazig 0.1.1\n", self.cli("--version"))
        self.cli("new", "../invalid", ok=False)
        self.cli("new", "one", "--unknown", ok=False)
        self.assertFalse((self.cwd / "one").exists())
        self.cli("new", "demo-blog", "--minimal")
        starter = self.cwd / "demo-blog"
        main = starter / "src/main.zig"
        original = main.read_bytes()
        self.cli("new", "demo-blog", ok=False)
        self.assertEqual(original, main.read_bytes())
        self.cwd = starter
        self.cli("test")
        self.assertIn("GET\t/\thome", self.cli("routes"))
        subprocess.run(["zig", "build"], cwd=self.cwd, check=True, timeout=120)
        check_runs_without_stdin(starter / "zig-out/bin" / ("demo-blog.exe" if os.name == "nt" else "demo-blog"), starter)
        for name in ("Caddyfile", "nginx.conf", "Dockerfile", "demo-blog.service", "demo-blog.env.example"):
            self.assertTrue((starter / "deploy" / name).is_file(), name)
        self.assertNotIn("@", (starter / "deploy/Dockerfile").read_text().replace("@sha", ""))
        self.assertIn("APP_ENV is development", self.cli("deploy:check", ok=False))
        production = dict(os.environ, APP_ENV="production", APP_DEBUG="false", SESSION_SECURE_COOKIE="true",
                          BAZIG_APP_KEY="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        checked = self.cli("deploy:check", env=production)
        self.assertIn("0 errors", checked)
        self.assertIn("migration status unavailable", checked)

    def test_watch(self):
        self.cli("new", "live-app", "--api")
        self.cwd /= "live-app"
        stale = self.cwd / "zig-out/dev-a/bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
        stale.parent.mkdir(parents=True)
        shutil.copy(CLI, stale)
        build = self.cwd / "build.zig"
        source = build.read_text().replace("b.installArtifact(exe);",
                                           'b.installArtifact(exe); b.installBinFile("build.zig", "notes.txt");')
        build.write_text(source)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        env = dict(os.environ, APP_PORT=str(port), APP_HOST="127.0.0.1")
        with subprocess.Popen([CLI, "serve"], cwd=self.cwd, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                              errors="replace") as server:
            events = queue.Queue()

            def read_output():
                for line in server.stdout:
                    events.put(line.rstrip())
                events.put(None)

            reader = threading.Thread(target=read_output, daemon=True)
            reader.start()

            def wait_for(prefix):
                messages = []
                while True:
                    try:
                        line = events.get(timeout=90)
                    except queue.Empty:
                        self.fail(f"Timed out waiting for {prefix}: {messages}")
                    if line is None:
                        self.fail(f"CLI exited waiting for {prefix}: {messages}")
                    self.assertFalse(line.startswith("bazig new NAME"), "started the stale bazig-app")
                    if line.startswith(prefix):
                        return line
                    messages.append(line)

            def read_post(base, value):
                with urllib.request.urlopen(base + "/api/posts/42", timeout=5) as response:
                    self.assertEqual(json.load(response), {"id": value})
                    return int(response.headers["X-Request-Id"])

            try:
                first = wait_for("http://127.0.0.1:")
                self.assertEqual(first, f"http://127.0.0.1:{port}")
                request_id = read_post(first, "42")
                record = json.loads(wait_for("{"))
                self.assertEqual(record["request_id"], request_id)
                self.assertEqual(record["route"], "/api/posts/:id")
                controller = self.cwd / "src/controllers/posts.zig"
                original = controller.read_text()
                controller.write_text(original.replace(".ok = input.params", '.ok = .{ .id = "updated" }').replace("show(_: *bazig.Context, input:", "show(_: *bazig.Context, _:"))
                second = wait_for("http://127.0.0.1:")
                self.assertEqual(first, second)
                read_post(second, "updated")
                controller.write_text("invalid Zig source")
                wait_for("bazig: build failed")
                read_post(second, "updated")
                controller.write_text(original)
                recovered = wait_for("http://127.0.0.1:")
                read_post(recovered, "42")
                dotenv = self.cwd / ".env"
                config = dotenv.read_text()
                dotenv.write_text("bad assignment")
                wait_for("bazig: configuration error")
                read_post(recovered, "42")
                dotenv.write_text(config)
                read_post(wait_for("http://127.0.0.1:"), "42")
                generated = self.cwd / "src/generated/data.zig"
                generated.parent.mkdir()
                generated.write_text("")
                time.sleep(5)
                output = [events.get_nowait() for _ in range(events.qsize())]
                self.assertFalse([line for line in output if line.startswith("http://")], output)
                build.write_text(source.replace("b.installArtifact(exe);",
                    'b.installArtifact(exe); b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{ .dest_sub_path = "other.exe" }).step);'))
                wait_for("bazig: multiple executables")
                read_post(first, "42")
            finally:
                server.stdin.close()
                try:
                    server.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    server.kill()
                    raise
                reader.join(timeout=5)
                server.stdout.close()
            self.assertEqual(server.returncode, 0)
            self.assertTrue(stale.is_file())

    def test_auth(self):
        self.cli("new", "identity", "--auth")
        self.cwd /= "identity"
        self.cli("test")
        self.assertIn("Applied 1 migrations", self.cli("migrate"))
        self.assertIn("applied\t0001_identity", self.cli("migrate:status"))
        self.assertIn("POST\t/login", self.cli("routes"))
        subprocess.run(["zig", "build"], cwd=self.cwd, check=True, timeout=120)
        exe = self.cwd / "zig-out/bin" / ("identity.exe" if os.name == "nt" else "identity")
        with subprocess.Popen([exe], cwd=self.cwd, env=dict(os.environ, APP_PORT="0"),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True) as server:
            try:
                base = server.stdout.readline().strip()
                with urllib.request.urlopen(base + "/login", timeout=10) as res:
                    self.assertIn("HttpOnly", res.headers["Set-Cookie"])
                    self.assertIn('name="_csrf"', res.read().decode())
            finally:
                server.stdin.close()
                server.wait(timeout=30)
        self.assertEqual(server.returncode, 0)
        self.assertIn("Rolled back 0001_identity", self.cli("migrate:rollback"))

    def test_web(self):
        self.cli("new", "notes-app", "--web")
        self.cwd /= "notes-app"
        self.assertTrue((self.cwd / "storage/.gitignore").is_file())
        self.assertIn("zig-pkg/", (self.cwd / ".gitignore").read_text())
        self.cli("test")
        self.assertIn("pending\t0002_notes", self.cli("migrate:status"))
        self.assertIn("Applied 2 migrations", self.cli("migrate"))
        self.assertIn("Rolled back 0002_notes", self.cli("migrate:rollback"))
        self.cli("migrate:fresh", "--unknown", ok=False)
        fresh = self.cli("migrate:fresh", "--seed")
        self.assertIn("Applied 2 migrations", fresh)
        self.assertIn("Seeded demo account", fresh)
        self.assertIn("applied\t0002_notes", self.cli("migrate:status"))
        self.assertIn("GET\t/\tnotes.index", self.cli("routes"))
        self.assertIn("Created user editor", self.cli("user:create", "editor", stdin="editor passphrase\n"))
        self.cli("user:create", "editor", stdin="editor passphrase\n", ok=False)
        self.assertIn("Backed up to storage/backup.sqlite", self.cli("db:backup", "storage/backup.sqlite"))
        self.assertTrue((self.cwd / "storage/backup.sqlite").is_file())

        missing = subprocess.run([CLI, "migrate"], cwd=self.cwd, text=True, capture_output=True,
                                 timeout=120, env=dict(os.environ, DB_DATABASE="missing/dir/app.sqlite"))
        self.assertEqual(missing.returncode, 1, missing.stdout + missing.stderr)
        self.assertIn("cannot open database missing/dir/app.sqlite", missing.stderr)
        self.assertNotIn("error return trace", missing.stderr)

        subprocess.run(["zig", "build"], cwd=self.cwd, check=True, timeout=120)
        self.browse_web_app()
        subprocess.run(["zig", "build", "-Dtarget=x86_64-linux", "--prefix", "zig-out/linux"],
                       cwd=self.cwd, check=True, timeout=180)

    def browse_web_app(self):
        exe = self.cwd / "zig-out/bin" / ("notes-app.exe" if os.name == "nt" else "notes-app")
        env = dict(os.environ, APP_PORT="0", APP_HOST="127.0.0.1")
        with subprocess.Popen([exe], cwd=self.cwd, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as server:
            try:
                base = server.stdout.readline().strip()
                self.assertTrue(base.startswith("http://127.0.0.1:"), base)
                jar = http.cookiejar.CookieJar()
                opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))

                def visit(path, form=None):
                    data = urllib.parse.urlencode(form).encode() if form is not None else None
                    with opener.open(base + path, data=data, timeout=10) as response:
                        return response.geturl(), response.read().decode()

                def token(page):
                    match = re.search(r'name="_csrf" value="([0-9a-f]{64})"', page)
                    self.assertIsNotNone(match, page)
                    return match.group(1)

                url, page = visit("/")
                self.assertTrue(url.endswith("/login"), url)
                url, page = visit("/login", {"_csrf": token(page), "username": "demo",
                                             "password": "bazig demo passphrase"})
                self.assertEqual(url, base + "/")
                self.assertIn("Welcome to Bazig", page)
                url, page = visit("/notes", {"_csrf": token(page), "body": "Typed <b>safely</b>"})
                self.assertIn("Typed &lt;b&gt;safely&lt;/b&gt;", page)
                url, page = visit("/logout", {"_csrf": token(page)})
                self.assertTrue(url.endswith("/login"), url)
                url, _ = visit("/")
                self.assertTrue(url.endswith("/login"), url)
            finally:
                server.stdin.close()
                server.wait(timeout=30)
        self.assertEqual(server.returncode, 0)

    def test_mvc(self):
        for suffix, flags in (("plain", []), ("identity", ["--auth"]), ("closed", ["--auth", "--registration=closed"])):
            parent = self.cwd
            self.cli("new", suffix, "--mvc", *flags)
            self.cwd /= suffix
            self.cli("migrate")
            self.cli("lang:check", "--strict")
            self.cli("test")
            routes = self.cli("routes")
            self.assertIn("notes.update", routes)
            self.assertEqual("/register" in routes, bool(flags) and "closed" not in suffix)
            self.assertFalse((self.cwd / "package.json").exists())
            self.cwd = parent

    def test_starter_options(self):
        for args in (
            ("bad", "--api", "--db=postgres"),
            ("bad", "--vue", "--db=postgres"),
            ("bad", "--web", "--db=mysql"),
            ("bad", "--auth", "--db=oracle"),
            ("bad", "--registration=closed"),
            ("bad", "--mvc", "--registration=closed"),
            ("bad", "--auth", "--registration=invite"),
            ("bad", "--auth", "--db=postgres", "--db=mysql"),
        ):
            with self.subTest(args=args):
                self.cli("new", *args, ok=False)
                self.assertFalse((self.cwd / "bad").exists())

        self.cli("new", "locked", "--auth", "--registration=closed")
        self.cwd /= "locked"
        self.assertNotIn("/register", self.cli("routes"))
        self.cli("test")
        self.cli("migrate")
        self.assertIn("Created admin root", self.cli("admin:create", "root", stdin="root passphrase 123\n"))
        self.cli("admin:create", "root", stdin="root passphrase 123\n", ok=False)
        self.cli("admin:create", "bad", stdin="short\n", ok=False)
        parent = self.cwd.parent
        self.cwd = parent
        self.cli("new", "open", "--auth")
        self.cwd /= "open"
        self.assertIn("/register", self.cli("routes"))
        self.cli("admin:create", "root", stdin="root passphrase 123\n", ok=False)

    def test_starter_databases(self):
        env = live_env()
        tested = 0
        for db, variable in (("postgres", "BAZIG_TEST_POSTGRES_URL"), ("mysql", "BAZIG_TEST_MYSQL_URL")):
            if variable not in env:
                continue
            tested += 1
            parent = self.cwd
            self.cli("new", f"identity-{db}", "--auth", f"--db={db}", "--registration=closed")
            self.cwd /= f"identity-{db}"
            routes = self.cli("routes")
            self.assertNotIn("/register", routes)
            self.cli("test", env=env)
            self.cwd = parent
        if not tested:
            self.skipTest("no live database URL configured")

    def test_package(self):
        env = dict(os.environ, BAZIG_PACKAGE_URL="https://example.org/bazig-0.1.0.tar.gz",
                   BAZIG_PACKAGE_HASH="bazig-0.1.0-" + "a" * 44)
        subprocess.run([CLI, "new", "pinned"], cwd=self.cwd, env=env, check=True)
        zon = (self.cwd / "pinned/build.zig.zon").read_text()
        for key in ("BAZIG_PACKAGE_URL", "BAZIG_PACKAGE_HASH"):
            self.assertIn(env[key], zon)
        del env["BAZIG_PACKAGE_HASH"]
        result = subprocess.run([CLI, "new", "unpinned"], cwd=self.cwd, env=env, capture_output=True)
        self.assertNotEqual(0, result.returncode)
        self.assertFalse((self.cwd / "unpinned").exists())

    def test_api(self):
        self.cli("new", "journal", "--api")
        self.cwd /= "journal"
        self.cli("openapi:generate")
        spec = json.loads((self.cwd / "openapi.json").read_text())
        self.assertIn("post", spec["paths"]["/api/posts"])
        self.cli("test")
        self.assertIn("GET\t/api/posts/:id\tposts.show", self.cli("routes"))
        subprocess.run(["zig", "build"], cwd=self.cwd, check=True, timeout=120)
        subprocess.run(["zig", "build", "-Dtarget=x86_64-linux", "--prefix", "zig-out/linux"],
                       cwd=self.cwd, check=True, timeout=120)

    def test_existing_dir_binary_name_and_version_warning(self):
        # Generate into an existing folder with brand files and README.md.
        existing = self.cwd / "demo-site"
        (existing / "brand").mkdir(parents=True)
        (existing / "brand/logo.svg").write_text("<svg/>")
        (existing / "README.md").write_text("# Keep my README\n")
        self.cli("new", "demo-site", "--minimal")
        self.assertEqual((existing / "README.md").read_text(), "# Keep my README\n")
        self.assertEqual((existing / "brand/logo.svg").read_text(), "<svg/>")
        self.assertIn('.name = "demo-site"', (existing / "build.zig").read_text())
        self.assertIn("/opt/demo-site/bin/demo-site", (existing / "deploy/demo-site.service").read_text())

        # A conflict leaves the folder untouched, so the command works once it is resolved.
        taken = self.cwd / "taken"
        (taken / "src").mkdir(parents=True)
        (taken / ".env").write_text("SECRET=1\n")
        (taken / ".gitignore").write_text("*.log\n")
        self.cli("new", "taken", "--minimal", ok=False)
        self.assertEqual({".env", ".gitignore", "src"}, {p.name for p in taken.iterdir()})
        self.assertEqual((taken / ".env").read_text(), "SECRET=1\n")
        (taken / ".env").unlink()
        kept = subprocess.run([CLI, "new", "taken", "--minimal"], cwd=self.cwd, text=True, capture_output=True, timeout=30)
        self.assertEqual(0, kept.returncode, kept.stderr)
        self.assertIn("kept your .gitignore", kept.stderr)
        self.assertEqual((taken / ".gitignore").read_text(), "*.log\n")
        self.assertTrue((taken / "src/main.zig").is_file())
        self.assertEqual([], list(taken.glob(".bazig-new-*")))

        # Generate in-place with `bazig new .`.
        inplace = self.cwd / "my-existing-app"
        inplace.mkdir()
        (inplace / "notes.txt").write_text("keep")
        saved_cwd = self.cwd
        self.cwd = inplace
        self.cli("new", ".", "--minimal")
        self.assertEqual((inplace / "notes.txt").read_text(), "keep")
        self.assertIn('.name = "my-existing-app"', (inplace / "build.zig").read_text())

        # Version mismatch warning when project framework version differs from CLI.
        fake_fw = self.cwd / "fake-fw"
        fake_fw.mkdir()
        (fake_fw / "build.zig.zon").write_text('.{ .name = .bazig, .version = "9.9.9" }\n')
        zon = (inplace / "build.zig.zon").read_text()
        (inplace / "build.zig.zon").write_text(re.sub(r'\.path = "[^"]+"', '.path = "fake-fw"', zon))
        warn_res = subprocess.run([CLI, "routes"], cwd=inplace, text=True, capture_output=True, timeout=30)
        self.assertIn("differs from project Bazig version 9.9.9", warn_res.stderr)
        (inplace / "build.zig.zon").write_text(re.sub(
            r'\.path = "[^"]+"', '.url = "https://example.org/vendor/bazig/archive/refs/tags/v8.8.8.tar.gz", .hash = "x"', zon))
        warn_res = subprocess.run([CLI, "routes"], cwd=inplace, text=True, capture_output=True, timeout=30)
        self.assertIn("differs from project Bazig version 8.8.8\n", warn_res.stderr)
        cli_ver = self.cli("--version").strip().split()[-1]
        (inplace / "build.zig.zon").write_text(re.sub(
            r'\.path = "[^"]+"', f'.url = "https://example.org/bazig/archive/refs/tags/v{cli_ver}.tar.gz", .hash = "x"', zon))
        same_res = subprocess.run([CLI, "routes"], cwd=inplace, text=True, capture_output=True, timeout=30)
        self.assertNotIn("differs from project Bazig version", same_res.stderr)
        self.cwd = saved_cwd


if __name__ == "__main__":
    unittest.main()
