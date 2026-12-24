import http.cookiejar
import json
import os
import secrets
import time
import urllib.request
import mailpit
import subprocess
import unittest
import vue_spa


class VueIdentity(unittest.TestCase):
    setUp = vue_spa.VueSpaStarter.setUp
    cli = vue_spa.VueSpaStarter.cli

    run_cmd = vue_spa.VueSpaStarter.run_cmd

    def check_browser(self, app, ui, mode="open"):
        chrome = vue_spa.find_chromium()
        if not chrome:
            self.skipTest("Chromium unavailable")
        port = vue_spa.free_port()
        exe = app / "zig-out/bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
        env = dict(os.environ, APP_PORT=str(port), APP_ENV="development")
        log = app / "development.log"
        with log.open("w") as stream, subprocess.Popen(
            [str(exe)], cwd=app, env=env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=stream, text=True,
        ) as server:
            try:
                base = server.stdout.readline().strip()
                self.assertEqual(base, f"http://127.0.0.1:{port}")
                self.run_cmd(["node", str(vue_spa.BROWSER_SCRIPT), base, chrome, ui, str(log), mode], app)
            finally:
                server.stdin.close()
                server.wait(timeout=30)

    def check_mail(self, app, binary, queued):
        smtp, ui, port = mailpit.ports(3)
        base = f"http://127.0.0.1:{port}"
        env = dict(os.environ, APP_PORT=str(port), APP_ENV="development", APP_URL=base,
                   MAIL_MAILER="smtp", MAIL_SECURITY="none", MAIL_HOST="127.0.0.1",
                   MAIL_FROM_ADDRESS="app@example.org", MAIL_PORT=str(smtp))
        if queued:
            env["MAIL_QUEUE_KEY"] = secrets.token_hex(32)
        exe = app / "zig-out/bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
        with subprocess.Popen([binary, "--quiet", "--disable-version-check", "--smtp-disable-rdns",
                               "--smtp", f"127.0.0.1:{smtp}", "--listen", f"127.0.0.1:{ui}"],
                              cwd=app) as sink:
            try:
                mailpit.wait(sink, smtp)
                with subprocess.Popen([exe], cwd=app, env=env, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, text=True) as server:
                    try:
                        self.assertEqual(server.stdout.readline().strip(), base)
                        client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
                        with client.open(base + "/api/account/session", timeout=10) as response:
                            csrf = json.load(response)["csrf"]
                        request = urllib.request.Request(base + "/api/account/forgot",
                            b"email=reader@example.org", {"Accept-Language": "fr", "X-CSRF-Token": csrf})
                        with client.open(request, timeout=10) as response:
                            self.assertEqual(response.status, 200)
                        for _ in range(100):
                            messages = mailpit.api(ui, "messages")["messages"]
                            if messages:
                                break
                            time.sleep(.1)
                        self.assertEqual(len(messages), 1)
                        msg = mailpit.api(ui, "message/" + messages[0]["ID"])
                        self.assertIn("votre mot de passe", msg["Subject"])
                        self.assertIn(base + "/settings", msg["Text"])
                    finally:
                        server.stdin.close()
                        server.wait(timeout=30)
            finally:
                sink.terminate()

    def test_auth_modes(self):
        for spa in (False, True):
            for ui in ("default", "none"):
                name = f"account-{int(spa)}-{ui}"
                flags = ["--vue", "--spa", "--auth"] if spa else ["--auth", "--vue"]
                out = self.cli("new", name, *flags, "--ui=" + ui)
                self.assertIn("bazig migrate", out)
                app = self.cwd / name
                types = (app / "resources/js/generated/lang.ts").read_text()
                self.assertIn("common.account.login", types)
                self.assertNotIn("auth.mail", types)
                self.cli("migrate", cwd=app)
                self.cli("test", cwd=app)
                self.cli("lang:check", "--strict", cwd=app)
                self.assertIn("/api/account/session", self.cli("routes", cwd=app))
                for args in (["ci", "--no-audit", "--no-fund"], ["run", "typecheck"], ["test"], ["run", "build"]):
                    self.run_cmd([vue_spa.NPM, *args], app)
                self.run_cmd(["zig", "build"], app)
                self.check_browser(app, ui)
                if ui == "default" and os.environ.get("BAZIG_MAILPIT"):
                    self.check_mail(app, os.path.abspath(os.environ["BAZIG_MAILPIT"]), queued=spa)

    def test_closed_registration(self):
        if not vue_spa.find_chromium():
            self.skipTest("Chromium unavailable")
        self.cli("new", "account-closed", "--vue", "--auth", "--registration=closed")
        app = self.cwd / "account-closed"
        config = (app / "resources/js/generated/config.ts").read_text()
        self.assertIn("registrationOpen = false", config)
        self.assertNotIn("/register", self.cli("routes", cwd=app))
        self.cli("migrate", cwd=app)
        self.cli("admin:create", "root", cwd=app, stdin="root passphrase 123\n")
        self.cli("test", cwd=app)
        for args in (["ci", "--no-audit", "--no-fund"], ["run", "typecheck"], ["test"], ["run", "build"]):
            self.run_cmd([vue_spa.NPM, *args], app)
        self.run_cmd(["zig", "build"], app)
        self.check_browser(app, "default", mode="closed")


if __name__ == "__main__":
    unittest.main()
