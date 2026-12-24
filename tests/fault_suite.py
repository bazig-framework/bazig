"""Linux only."""
from pathlib import Path
import hashlib
import http.client
import json
import os
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin/bazig-services"
TOKEN = "0123456789abcdef0123456789abcdef"
AUTH = {"Authorization": "Bearer " + TOKEN}
PG_IMAGE = os.environ.get("FAULT_PG_IMAGE", "postgres:18-alpine")
REDIS_IMAGE = os.environ.get("FAULT_REDIS_IMAGE", "redis:8-alpine")
SOAK_SECONDS = int(os.environ.get("FAULT_SOAK_SECONDS", "3600"))
LEASE_S = 60  # queue.workers.Config.lease_ms default, used by the media worker
TAG = f"bazig-fault-{os.getpid()}"


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def wait_for(predicate, timeout, interval=0.2, what="condition"):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval)
    raise AssertionError(f"timed out after {timeout}s waiting for {what}")


def docker(*args, check=True, **kwargs):
    return subprocess.run(["docker", *args], check=check, capture_output=True, **kwargs)


class Postgres:
    def __init__(self, name):
        self.name = name
        self.port = free_port()
        docker("run", "-d", "--name", name, "-e", "POSTGRES_PASSWORD=bazig", "-p", f"127.0.0.1:{self.port}:5432", PG_IMAGE)
        self.wait_ready()

    def ready(self):
        return docker("exec", self.name, "pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres", check=False).returncode == 0

    def wait_ready(self):
        wait_for(self.ready, 60, 0.3, f"{self.name} to accept connections")

    def url(self, db):
        return f"postgres://postgres:bazig@127.0.0.1:{self.port}/{db}?sslmode=disable"

    def createdb(self, db):
        docker("exec", self.name, "createdb", "-U", "postgres", db)

    def sql(self, db, query):
        out = docker("exec", self.name, "psql", "-U", "postgres", "-d", db, "-tAc", query, text=True)
        return out.stdout.strip()

    def remove(self):
        docker("rm", "-f", "-v", self.name, check=False)


class Redis:
    def __init__(self, name):
        self.name = name
        self.port = free_port()
        docker("run", "-d", "--name", name, "-p", f"127.0.0.1:{self.port}:6379", REDIS_IMAGE, "redis-server", "--save", "", "--appendonly", "no")
        self.wait_ready()

    def wait_ready(self):
        wait_for(lambda: docker("exec", self.name, "redis-cli", "ping", check=False).stdout.strip() == b"PONG", 30, 0.2, "Redis")

    def remove(self):
        docker("rm", "-f", "-v", self.name, check=False)


class App:

    def __init__(self, case, pg, db, redis=None, extra=None, home=None):
        self.case = case
        self.pg = pg
        self.db = db
        self.dir = Path(home or tempfile.mkdtemp(prefix="bazig-fault-"))
        self.env = dict(os.environ)
        self.env.update({
            "APP_ENV": "production",
            "DB_URL": pg.url(db),
            "STORAGE_DIR": str(self.dir / "storage"),
            "UPLOAD_TMP": str(self.dir / "uploads"),
            "ADMIN_TOKEN": TOKEN,
        })
        if redis:
            self.env.update({"REDIS_HOST": "127.0.0.1", "REDIS_PORT": str(redis.port)})
        self.env.update(extra or {})
        self.procs = []
        self.port = None
        case.addCleanup(self.close)

    def command(self, *args, timeout=60):
        out = subprocess.run([str(EXE), *args], cwd=self.dir, env=self.env, capture_output=True, text=True, timeout=timeout)
        if out.returncode != 0:
            raise AssertionError(f"{args} exited {out.returncode}: {out.stdout}{out.stderr}")
        return out.stdout

    def spawn(self, *args, name):
        log = open(self.dir / f"{name}.log", "wb")
        proc = subprocess.Popen([str(EXE), *args], cwd=self.dir, env=self.env, stdout=log, stderr=subprocess.STDOUT)
        log.close()
        self.procs.append(proc)
        return proc

    def serve(self, port=None):
        self.port = port or free_port()
        self.env["APP_PORT"] = str(self.port)
        proc = self.spawn(name="web")
        wait_for(lambda: proc.poll() is not None or can_connect(self.port), 20, 0.05, "the web process")
        if proc.poll() is not None:
            raise AssertionError(f"web exited {proc.returncode}: {self.log('web')}")
        return proc

    def log(self, name):
        path = self.dir / f"{name}.log"
        return path.read_text(errors="replace")[-4000:] if path.exists() else ""

    def client(self):
        return Client(self.port)

    def close(self):
        for proc in self.procs:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        shutil.rmtree(self.dir, ignore_errors=True)


def can_connect(port):
    try:
        socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
        return True
    except OSError:
        return False


def rss_kib(pid):
    with open(f"/proc/{pid}/status") as status:
        for line in status:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    raise AssertionError("no VmRSS")


def multipart(content):
    body = (b"--B\r\nContent-Disposition: form-data; name=\"asset\"; filename=\"cover.txt\"\r\n\r\n" + content + b"\r\n--B--\r\n")
    return body, {"Content-Type": "multipart/form-data; boundary=B", **AUTH}


class Client:
    """A keep-alive HTTP client. Outcomes: ok, 4xx, 5xx, refused (nothing sent) or failed (sent on a
    fresh connection without a complete response).
    """

    def __init__(self, port, timeout=15):
        self.port = port
        self.timeout = timeout
        self.conn = None

    def close(self):
        if self.conn:
            self.conn.close()
            self.conn = None

    def request(self, method, path, body=None, headers=None):
        reused = self.conn is not None
        if not self.conn:
            self.conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=self.timeout)
            try:
                self.conn.connect()
            except (ConnectionRefusedError, ConnectionResetError):
                # Nothing was sent: the listener refused or reset the handshake.
                self.close()
                return "refused", None, b""
        try:
            self.conn.request(method, path, body=body, headers=headers or {})
            response = self.conn.getresponse()
            data = response.read()
        except (http.client.HTTPException, OSError) as err:
            self.close()
            if reused and method == "GET" and isinstance(err, (http.client.RemoteDisconnected, ConnectionResetError, BrokenPipeError)):
                return self.request(method, path, body, headers)
            return "failed", err, b""
        if response.will_close:
            self.close()
        kind = "ok" if response.status < 400 else "4xx" if response.status < 500 else "5xx"
        return kind, response.status, data

    def json(self, method, path, body=None, headers=None, expect=200):
        kind, status, data = self.request(method, path, body, headers)
        if status != expect:
            raise AssertionError(f"{method} {path}: {kind} {status} {data[:300]!r}")
        return json.loads(data) if data else None


class Load:
    """Background threads that call `step(client)` and record (time, outcome)."""

    def __init__(self, port, step, threads, pause=0.0):
        self.port, self.step, self.pause = port, step, pause
        self.records = []
        self.lock = threading.Lock()
        self.stopping = threading.Event()
        self.threads = [threading.Thread(target=self.run, daemon=True) for _ in range(threads)]
        for thread in self.threads:
            thread.start()

    def run(self):
        client = Client(self.port)
        while not self.stopping.is_set():
            kind, detail, _ = self.step(client)
            with self.lock:
                self.records.append((time.monotonic(), kind, detail))
            if kind == "refused":
                time.sleep(0.05)
            elif self.pause:
                time.sleep(self.pause)
        client.close()

    def stop(self):
        self.stopping.set()
        for thread in self.threads:
            thread.join(30)
        return self.records


def count(records, *kinds, after=0.0):
    return sum(1 for at, kind, _ in records if kind in kinds and at >= after)


class Stream:
    """Reads `/notifications/stream` on a background thread."""

    def __init__(self, port):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.sock.sendall(b"GET /notifications/stream HTTP/1.1\r\nHost: fault\r\nAccept: text/event-stream\r\n\r\n")
        self.sock.settimeout(None)
        self.data = b""
        self.lock = threading.Lock()
        threading.Thread(target=self.read, daemon=True).start()
        wait_for(lambda: b"event: ready" in self.text(), 10, 0.05, "the stream's ready event")

    def read(self):
        while True:
            try:
                chunk = self.sock.recv(4096)
            except OSError:
                return
            if not chunk:
                return
            with self.lock:
                self.data += chunk

    def text(self):
        with self.lock:
            return self.data

    def close(self):
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.sock.close()


@unittest.skipUnless(os.name == "posix" and shutil.which("docker") and EXE.exists(), "needs Linux, Docker and zig-out/bin/bazig-services")
class FaultSuite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pg = Postgres(TAG + "-pg")
        cls.redis = Redis(TAG + "-redis")
        cls.dbs = 0

    @classmethod
    def tearDownClass(cls):
        cls.pg.remove()
        cls.redis.remove()

    def app(self, redis=False, extra=None):
        type(self).dbs += 1
        db = f"fault{type(self).dbs}"
        self.pg.createdb(db)
        app = App(self, self.pg, db, self.redis if redis else None, extra)
        app.command("migrate")
        app.command("seed")
        return app

    def test_1_postgres_restart_recovers_the_pool(self):
        app = self.app(extra={"BAZIG_WORKERS": "8"})
        app.serve()

        def step(client):
            kind, status, _ = client.request("GET", "/health/ready")
            if kind != "ok":
                return kind, status, b""
            return client.request("POST", "/articles", json.dumps({"title": "Under load"}), {"Content-Type": "application/json", **AUTH})

        load = Load(app.port, step, threads=6, pause=0.01)
        time.sleep(2)
        docker("restart", "-t", "2", self.pg.name)
        self.pg.wait_ready()
        back = time.monotonic()
        time.sleep(8)
        records = load.stop()
        settled = back + 3
        self.assertGreater(count(records, "ok", after=settled), 50)
        self.assertEqual(0, count(records, "5xx", "failed", "refused", after=settled), "the pool still fails after PostgreSQL returned")
        print(f"\n  postgres restart: {count(records, 'ok')} ok, {count(records, '5xx', 'failed')} failed during the outage")

    def test_2_redis_drop_follows_q76(self):
        app = self.app(redis=True)
        web = app.serve()
        worker = app.spawn("queue:work", name="media")
        client = app.client()
        stream = Stream(app.port)
        published = []

        def publish(title):
            article = client.json("POST", "/articles", json.dumps({"title": title}), {"Content-Type": "application/json", **AUTH}, expect=201)
            client.json("POST", f"/articles/{article['id']}/publish", "", AUTH, expect=202)
            published.append(article["id"])
            return article["id"]

        def notify_jobs():
            return int(self.pg.sql(app.db, "SELECT count(*) FROM bazig_jobs WHERE queue_name='notify'"))

        first = publish("Before the drop")
        wait_for(lambda: f'"article_id":{first}'.encode() in stream.text(), 20, 0.1, "a live notification")

        docker("stop", "-t", "1", self.redis.name)
        during = publish("While Redis is down")
        wait_for(lambda: notify_jobs() == 4, 30, 0.3, "durable notifications while Redis is down")
        self.assertEqual("200", str(client.request("GET", "/health/ready")[1]))
        self.assertIsNone(worker.poll(), "the media worker exited while Redis was down")

        docker("start", self.redis.name)
        self.redis.wait_ready()
        time.sleep(1)

        def resumed():
            after = publish("After Redis returned")
            try:
                wait_for(lambda: f'"article_id":{after}'.encode() in stream.text(), 5, 0.1)
                return True
            except AssertionError:
                return False

        wait_for(resumed, 45, 0.5, "live notifications after Redis returned")
        self.assertEqual("0", self.pg.sql(app.db, "SELECT count(*) FROM bazig_jobs WHERE failed_ms IS NOT NULL"), app.log("media"))
        wait_for(lambda: notify_jobs() == 2 * len(published), 30, 0.3, "one fan-out per publication")
        time.sleep(2)
        self.assertEqual(2 * len(published), notify_jobs(), app.log("media"))
        self.assertNotIn(f'"article_id":{during}'.encode(), stream.text(), "a lost live notification must not be replayed")
        stream.close()
        client.close()
        web.send_signal(signal.SIGTERM)
        self.assertEqual(0, web.wait(15), app.log("web"))

    def test_3_sigterm_under_load_drains_without_failed_requests(self):
        app = self.app(extra={"BAZIG_WORKERS": "8"})
        web = app.serve()
        client = app.client()
        client.json("GET", "/articles/1")
        client.close()
        # One keep-alive client per worker, like a proxy capped at BAZIG_WORKERS upstream
        # connections. Extra clients would wait unaccepted in the kernel backlog, which any
        # server resets when it stops listening.
        load = Load(app.port, lambda c: c.request("GET", "/health/ready"), threads=8)
        time.sleep(2)
        sent = time.monotonic()
        web.send_signal(signal.SIGTERM)
        self.assertEqual(0, web.wait(15), app.log("web"))
        time.sleep(1)
        records = load.stop()
        self.assertGreater(count(records, "ok"), 100)
        failed = [(round(at - sent, 3), kind, repr(detail)) for at, kind, detail in records if kind in ("failed", "5xx")]
        self.assertEqual([], failed[:10], f"{len(failed)} failed requests around SIGTERM")
        print(f"\n  sigterm: {count(records, 'ok')} ok, {count(records, 'refused')} refused after the listener closed")

    def test_4_killed_worker_job_is_retried_after_its_lease(self):
        app = self.app()
        app.serve()
        content = b"asset for the killed worker"
        body, headers = multipart(content)
        app.client().json("POST", "/articles/1/assets", body, headers, expect=202)
        key = self.pg.sql(app.db, "SELECT object_key FROM assets WHERE id=1")
        stored = app.dir / "storage" / key
        self.assertEqual(content, stored.read_bytes())
        # A FIFO blocks the job inside its handler, so the kill always lands mid-job.
        stored.unlink()
        os.mkfifo(stored)
        worker = app.spawn("queue:work", name="media-1")
        wait_for(lambda: self.pg.sql(app.db, "SELECT attempts FROM bazig_jobs WHERE queue_name='media'") == "1", 20, 0.1, "the job to be reserved")
        time.sleep(0.5)
        worker.kill()
        worker.wait()
        killed = time.monotonic()
        lease_left_ms = int(self.pg.sql(app.db, "SELECT lease_until - (extract(epoch from clock_timestamp()) * 1000)::bigint FROM bazig_jobs WHERE queue_name='media'"))
        stored.unlink()
        stored.write_bytes(content)
        app.spawn("queue:work", name="media-2")
        processed = lambda: self.pg.sql(app.db, "SELECT processed_ms IS NOT NULL FROM assets WHERE id=1") == "t"
        wait_for(processed, LEASE_S + 30, 0.5, "the retried job")
        waited = time.monotonic() - killed
        self.assertGreaterEqual(waited, lease_left_ms / 1000 - 2, "the job ran again before its lease expired")
        self.assertEqual("0", self.pg.sql(app.db, "SELECT count(*) FROM bazig_jobs"))
        digest = (app.dir / "storage/processed/1.sha256").read_text()
        self.assertEqual(hashlib.sha256(content).hexdigest(), digest)

    def test_5_slow_clients_are_released_by_header_body_and_idle_timeouts(self):
        header_s, request_s, workers = 1.0, 3.0, 4
        app = self.app(extra={"BAZIG_WORKERS": str(workers), "BAZIG_HEADER_MS": "1000", "BAZIG_REQUEST_MS": "3000"})
        app.serve()

        def closed_after(sock, started):
            sock.settimeout(request_s + 10)
            try:
                while sock.recv(4096):
                    pass
            except OSError:
                pass
            return time.monotonic() - started

        def flood(kind):
            socks = []
            for _ in range(workers):
                sock = socket.create_connection(("127.0.0.1", app.port))
                if kind == "header":
                    sock.sendall(b"GET /articles/1 HTTP/1.1\r\nHost: fault\r\n")
                elif kind == "idle":
                    sock.sendall(b"GET /health/live HTTP/1.1\r\nHost: fault\r\n\r\n")
                else:
                    sock.sendall(b"POST /articles HTTP/1.1\r\nHost: fault\r\nContent-Type: application/json\r\nAuthorization: Bearer " + TOKEN.encode() + b"\r\nContent-Length: 100\r\n\r\n{")
                socks.append(sock)
            return socks, time.monotonic()

        for kind, low, high in (("header", header_s - 0.3, header_s + 1.5), ("idle", header_s - 0.3, header_s + 1.5), ("body", request_s - 0.3, request_s + 1.5)):
            socks, started = flood(kind)
            probe = Client(app.port, timeout=request_s + 10)
            kind_, status, _ = probe.request("GET", "/health/live")
            served = time.monotonic() - started
            probe.close()
            results = []
            threads = [threading.Thread(target=lambda s=s: results.append(closed_after(s, started))) for s in socks]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
            for sock in socks:
                sock.close()
            self.assertEqual(("ok", 200), (kind_, status), kind)
            self.assertLess(served, high + 0.5, f"{kind}: a waiting request was served after {served:.2f}s")
            self.assertLess(max(results), high, f"{kind} flood held connections for {max(results):.2f}s")
            self.assertGreaterEqual(min(results), low, f"{kind} connections closed early at {min(results):.2f}s")
            print(f"\n  {kind}: released in {min(results):.2f}-{max(results):.2f}s, waiting request served in {served:.2f}s")

    def test_6_backup_restores_into_an_empty_host(self):
        app = self.app()
        app.serve()
        client = app.client()
        content = b"media that must survive the restore"
        body, headers = multipart(content)
        client.json("POST", "/articles/1/assets", body, headers, expect=202)
        client.json("POST", "/articles/1/publish", "", AUTH, expect=202)
        app.command("queue:work", "--stop-when-empty")
        backup = Path(tempfile.mkdtemp(prefix="bazig-backup-"))
        self.addCleanup(shutil.rmtree, backup, True)
        with open(backup / "app.dump", "wb") as dump:
            subprocess.run(["docker", "exec", self.pg.name, "pg_dump", "--format=custom", "-U", "postgres", "-d", app.db], stdout=dump, check=True)
        subprocess.run(["tar", "-C", str(app.dir), "-czf", str(backup / "storage.tgz"), "storage"], check=True)
        before = {p.relative_to(app.dir / "storage"): p.read_bytes() for p in (app.dir / "storage").rglob("*") if p.is_file()}

        empty = Postgres(TAG + "-restore")
        self.addCleanup(empty.remove)
        empty.createdb("app")
        with open(backup / "app.dump", "rb") as dump:
            subprocess.run(["docker", "exec", "-i", empty.name, "pg_restore", "-U", "postgres", "--dbname=app"], stdin=dump, check=True)
        restored = App(self, empty, "app")
        subprocess.run(["tar", "-C", str(restored.dir), "-xzf", str(backup / "storage.tgz")], check=True)
        restored.serve()
        rc = restored.client()
        self.assertEqual({"id": 1, "title": "Background services", "published": True, "assets": 1, "processed": 1}, rc.json("GET", "/articles/1"))
        kind, status, page = rc.request("GET", "/")
        self.assertEqual(200, status)
        self.assertIn(b"Article notifications", page)
        after = {p.relative_to(restored.dir / "storage"): p.read_bytes() for p in (restored.dir / "storage").rglob("*") if p.is_file()}
        self.assertEqual(before, after)
        self.assertEqual(hashlib.sha256(content).hexdigest().encode(), after[Path("processed/1.sha256")])
        body, headers = multipart(b"new media after the restore")
        self.assertEqual({"asset": 2}, rc.json("POST", "/articles/1/assets", body, headers, expect=202))
        self.assertEqual(2, rc.json("POST", "/articles", json.dumps({"title": "Restored"}), {"Content-Type": "application/json", **AUTH}, expect=201)["id"])

    def test_7_soak_keeps_memory_flat(self):
        app = self.app(redis=True)
        web = app.serve()
        media = app.spawn("queue:work", name="media")
        notify = app.spawn("notify:work", name="notify")
        lock = threading.Lock()
        created = [1]

        def reader(client):
            with lock:
                article = created[int(time.monotonic() * 1000) % len(created)]
            kind, status, data = client.request("GET", f"/articles/{article}")
            return client.request("GET", "/health/ready") if kind == "ok" else (kind, status, data)

        def writer(client):
            kind, status, data = client.request("POST", "/articles", json.dumps({"title": "Soak"}), {"Content-Type": "application/json", **AUTH})
            if kind != "ok":
                return kind, status, data
            article = json.loads(data)["id"]
            body, headers = multipart(os.urandom(2048))
            kind, status, data = client.request("POST", f"/articles/{article}/assets", body, headers)
            if kind != "ok":
                return kind, status, data
            with lock:
                created.append(article)
            return client.request("POST", f"/articles/{article}/publish", "", AUTH)

        def streamer(_client):
            try:
                Stream(app.port).close()
                return "ok", 200, b""
            except (OSError, AssertionError) as err:
                return "failed", err, b""

        loads = [Load(app.port, reader, threads=4, pause=0.005), Load(app.port, writer, threads=1, pause=0.2), Load(app.port, streamer, threads=1, pause=1.0)]
        samples = {"web": [], "media": [], "notify": []}
        started = time.monotonic()
        while time.monotonic() - started < SOAK_SECONDS:
            for name, proc in (("web", web), ("media", media), ("notify", notify)):
                self.assertIsNone(proc.poll(), f"{name} exited: {app.log(name)}")
                samples[name].append(rss_kib(proc.pid))
            time.sleep(min(10, max(1, SOAK_SECONDS / 60)))
        records = [r for load in loads for r in load.stop()]
        ok, bad = count(records, "ok"), count(records, "5xx", "failed", "refused")
        failed_jobs = self.pg.sql(app.db, "SELECT count(*) FROM bazig_jobs WHERE failed_ms IS NOT NULL")
        print(f"\n  soak {SOAK_SECONDS}s: {ok} ok, {bad} failed, {len(created)} articles, {failed_jobs} failed jobs")
        for name, series in samples.items():
            n = len(series)
            warm = series[n // 5: 2 * n // 5] or series
            tail = series[4 * n // 5:] or series
            growth = sum(tail) / len(tail) - sum(warm) / len(warm)
            quarters = [series[min(n - 1, i * n // 4)] for i in range(5)]
            print(f"  {name}: RSS {min(series)}-{max(series)} KiB, quarters {quarters}, steady-state growth {growth:.0f} KiB over {n} samples")
            self.assertLess(growth, max(4096, 0.05 * max(warm)), f"{name} RSS keeps growing: {series}")
        self.assertEqual(0, bad)
        self.assertEqual("0", failed_jobs)


if __name__ == "__main__":
    unittest.main(warnings="ignore")
