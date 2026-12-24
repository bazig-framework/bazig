import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import vue_spa

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin" / ("bazig-chat.exe" if os.name == "nt" else "bazig-chat")
# Node's WebSocket is an implementation independent of Bazig's.
CLIENT = """
const assert = require("node:assert");
const url = process.argv[1].replace("http", "ws") + "/chat";
const within = (p) => Promise.race([p, new Promise((_, no) => setTimeout(no, 10000, new Error("timeout")).unref())]);
const open = () => within(new Promise((ok, no) => {
  const s = new WebSocket(url);
  s.got = [];
  s.onmessage = (e) => { s.got.push(e.data); s.wake?.(); };
  s.onopen = () => ok(s);
  s.onerror = () => no(new Error("refused"));
}));
const until = (s, n) => within(new Promise((ok) => { s.wake = () => s.got.length >= n && ok(); s.wake(); }));
const closed = (s) => within(new Promise((ok) => { s.onclose = (e) => ok(e); }));
(async () => {
  const [a, b] = [await open(), await open()];
  const sent = Array.from({ length: 200 }, (_, i) => `m\\u00e9ssage ${i}`);
  for (const text of sent) a.send(text);
  await Promise.all([until(a, 200), until(b, 200)]);
  assert.deepEqual(a.got, sent);
  assert.deepEqual(b.got, sent);
  const left = closed(b);
  b.close(3000, "bye");
  assert.equal((await left).code, 3000);
  a.send("still here");
  await until(a, 201);
  const refused = closed(a);
  a.send("x".repeat(2000));
  const end = await refused;
  assert.equal(end.code, 1009);
  assert.ok(end.wasClean);
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
"""


class Chat(unittest.TestCase):
    def serve(self, **settings):
        self.assertTrue(EXE.is_file(), f"{EXE} is missing; run zig build first")
        env = dict(os.environ, APP_HOST="127.0.0.1", APP_PORT="0", **settings)
        server = subprocess.Popen([str(EXE)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

        def stop():
            server.communicate(timeout=30)
            self.assertEqual(server.returncode, 0)

        self.addCleanup(stop)
        return server.stdout.readline().strip()

    def test_node_clients_share_a_room(self):
        modes = [{}] if os.name == "nt" else [{}, {"BAZIG_EPOLL_CONNECTIONS": "64"}]
        for settings in modes:
            with self.subTest(settings):
                result = subprocess.run(["node", "-e", CLIENT, self.serve(**settings)], text=True, capture_output=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_chromium_connects_from_the_page(self):
        chromium = vue_spa.find_chromium()
        if not chromium:
            self.skipTest("Chromium unavailable")
        with tempfile.TemporaryDirectory(prefix="bazig-chat-", ignore_cleanup_errors=True) as profile:
            result = subprocess.run(
                [chromium, "--headless=new", "--disable-gpu", "--no-first-run", f"--user-data-dir={profile}",
                 "--virtual-time-budget=3000", "--dump-dom", self.serve() + "/"],
                text=True, encoding="utf-8", capture_output=True, timeout=60,
            )
        self.assertIn('role="status">Connected<', result.stdout, result.stderr)


if __name__ == "__main__":
    unittest.main()
