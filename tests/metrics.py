from pathlib import Path
import math
import os
import re
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin" / ("bazig-services.exe" if os.name == "nt" else "bazig-services")
NAME = re.compile(r"^[a-zA-Z_:][a-zA-Z0-9_:]*$")
LABEL = re.compile(r"[a-zA-Z_][a-zA-Z0-9_]*")
VALID_TYPES = {"counter", "gauge", "histogram", "summary", "untyped"}


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def parse_sample(line, number):
    match = re.match(r"^([a-zA-Z_:][a-zA-Z0-9_:]*)", line)
    if not match:
        raise AssertionError(f"line {number}: missing metric name")
    name = match.group(1)
    i = match.end()
    labels = {}
    if i < len(line) and line[i] == "{":
        i += 1
        if i < len(line) and line[i] == "}":
            i += 1
        else:
            while True:
                label = LABEL.match(line, i)
                if not label or label.end() == i:
                    raise AssertionError(f"line {number}: bad label near {line[i:]!r}")
                label_name = label.group(0)
                i = label.end()
                if line[i:i + 2] != '="':
                    raise AssertionError(f"line {number}: expected =\"" )
                i += 2
                chars = []
                while True:
                    if i >= len(line):
                        raise AssertionError(f"line {number}: unterminated label")
                    char = line[i]
                    i += 1
                    if char == '"':
                        break
                    if char == "\\":
                        if i >= len(line) or line[i] not in "\\\"n":
                            raise AssertionError(f"line {number}: invalid escape")
                        chars.append("\n" if line[i] == "n" else line[i])
                        i += 1
                    else:
                        if char == "\n":
                            raise AssertionError(f"line {number}: newline in label")
                        chars.append(char)
                if label_name in labels:
                    raise AssertionError(f"line {number}: duplicate label {label_name}")
                labels[label_name] = "".join(chars)
                if line[i:i + 1] == ",":
                    i += 1
                    continue
                if line[i:i + 1] == "}":
                    i += 1
                    break
                raise AssertionError(f"line {number}: expected comma or closing brace")
    if line[i:i + 1] != " ":
        raise AssertionError(f"line {number}: missing value separator")
    tokens = line[i:].split()
    if len(tokens) not in (1, 2):
        raise AssertionError(f"line {number}: expected value and optional timestamp")
    try:
        value = float(tokens[0])
    except ValueError:
        raise AssertionError(f"line {number}: bad value {tokens[0]!r}")
    if not math.isfinite(value):
        raise AssertionError(f"line {number}: non-finite value {tokens[0]!r}")
    if len(tokens) == 2:
        int(tokens[1])
    return name, labels, value


def parse_prometheus(text):
    if not text.endswith("\n"):
        raise AssertionError("missing final newline")
    help_text = {}
    types = {}
    samples = {}
    for number, line in enumerate(text.splitlines(), 1):
        if not line:
            raise AssertionError(f"line {number}: blank line")
        if line.startswith("#"):
            parts = line.split(None, 3)
            if len(parts) < 3 or parts[0] != "#":
                raise AssertionError(f"line {number}: malformed comment {line!r}")
            kind = parts[1]
            if kind not in ("HELP", "TYPE"):
                continue
            if len(parts) < 4:
                raise AssertionError(f"line {number}: metadata needs text")
            name, value = parts[2], parts[3]
            if not NAME.match(name):
                raise AssertionError(f"line {number}: bad metric name {name!r}")
            target = help_text if kind == "HELP" else types
            if name in target:
                raise AssertionError(f"line {number}: duplicate {kind} for {name}")
            if kind == "TYPE" and value not in VALID_TYPES:
                raise AssertionError(f"line {number}: bad type {value!r}")
            target[name] = value
            continue
        name, labels, value = parse_sample(line, number)
        key = (name, tuple(sorted(labels.items())))
        if key in samples:
            raise AssertionError(f"line {number}: duplicate series {key}")
        samples[key] = value

    families = {name: {"type": kind, "samples": {}} for name, kind in types.items()}
    histogram_bases = {name for name, kind in types.items() if kind == "histogram"}
    for (name, labels), value in samples.items():
        family = name
        suffix = None
        if name not in families:
            for ending in ("_bucket", "_sum", "_count"):
                if name.endswith(ending) and name[: -len(ending)] in histogram_bases:
                    family = name[: -len(ending)]
                    suffix = ending
                    break
        if family not in families:
            raise AssertionError(f"sample {name} has no TYPE")
        kind = families[family]["type"]
        if kind == "histogram":
            if suffix is None:
                raise AssertionError(f"histogram {family} has unexpected sample {name}")
            has_le = any(key == "le" for key, _ in labels)
            if suffix == "_bucket" and not has_le:
                raise AssertionError(f"histogram bucket {name} lacks le")
            if suffix != "_bucket" and has_le:
                raise AssertionError(f"histogram {name} must not have le")
        elif name != family:
            raise AssertionError(f"{kind} {family} has unexpected sample {name}")
        if family not in help_text:
            raise AssertionError(f"family {family} lacks HELP")
        families[family]["samples"][(name, labels)] = value

    for family, info in families.items():
        if info["type"] != "histogram":
            continue
        groups = {}
        counts = {}
        sums = {}
        for (name, labels), value in info["samples"].items():
            label_map = dict(labels)
            base_labels = tuple(sorted((k, v) for k, v in label_map.items() if k != "le"))
            if name == f"{family}_bucket":
                groups.setdefault(base_labels, []).append((label_map["le"], value))
            elif name == f"{family}_count":
                counts[base_labels] = value
            elif name == f"{family}_sum":
                sums[base_labels] = value
        for base_labels, buckets in groups.items():
            parsed = []
            for le, value in buckets:
                if not value.is_integer() or value < 0:
                    raise AssertionError(f"bad bucket count in {family}")
                if le == "+Inf":
                    parsed.append((math.inf, value))
                else:
                    bound = float(le)
                    if not math.isfinite(bound):
                        raise AssertionError(f"bad bucket bound {le!r} in {family}")
                    parsed.append((bound, value))
            bounds = [bound for bound, _ in parsed]
            if bounds.count(math.inf) != 1 or bounds[-1] != math.inf or bounds != sorted(bounds):
                raise AssertionError(f"histogram {family} buckets are not sorted with one final +Inf")
            values = [value for _, value in parsed]
            if values != sorted(values):
                raise AssertionError(f"histogram {family} buckets are not cumulative")
            if base_labels not in counts or base_labels not in sums:
                raise AssertionError(f"histogram {family} lacks _sum or _count")
            if not counts[base_labels].is_integer() or counts[base_labels] != values[-1]:
                raise AssertionError(f"histogram {family} +Inf does not match _count")
            if not math.isfinite(sums[base_labels]) or sums[base_labels] < 0:
                raise AssertionError(f"histogram {family} has a bad sum")
    return families


def sample_value(families, family, **labels):
    for (name, sample_labels), value in families[family]["samples"].items():
        if name == family and dict(sample_labels) == labels:
            return value
    raise AssertionError(f"missing {family}{labels}")


def scrape(port):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/metrics", timeout=5) as response:
        content_type = response.headers.get("Content-Type", "")
        body = response.read().decode("utf-8")
    return content_type, body


class Metrics(unittest.TestCase):
    def test_scrape_output_parses_and_main_port_has_no_metrics_route(self):
        if not EXE.is_file():
            self.fail(f"{EXE} is missing; run zig build first")
        main_port = free_port()
        metrics_port = free_port()
        token = "0123456789abcdef0123456789abcdef"
        with tempfile.TemporaryDirectory(prefix="bazig metrics ") as temp:
            env = dict(
                os.environ,
                DB_DATABASE=str(Path(temp) / "services.sqlite"),
                STORAGE_DIR=str(Path(temp) / "assets"),
                UPLOAD_TMP=str(Path(temp) / "uploads"),
                APP_HOST="127.0.0.1",
                APP_PORT=str(main_port),
                APP_ENV="development",
                APP_DEBUG="false",
                ADMIN_TOKEN=token,
                BAZIG_METRICS_ADDR=f"127.0.0.1:{metrics_port}",
            )
            for command in (["migrate"], ["seed"]):
                result = subprocess.run([str(EXE), *command], cwd=temp, env=env, text=True, capture_output=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            with subprocess.Popen(
                [str(EXE)], cwd=temp, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, text=True, errors="replace",
            ) as server:
                try:
                    base = server.stdout.readline().strip()
                    self.assertEqual(base, f"http://127.0.0.1:{main_port}")
                    for path, status in (("/health/live", 200), ("/health/ready", 200), ("/articles/1", 200), ("/missing", 404)):
                        try:
                            with urllib.request.urlopen(base + path, timeout=5) as response:
                                self.assertEqual(response.status, status)
                        except urllib.error.HTTPError as error:
                            self.assertEqual(error.code, status)
                            error.close()

                    with self.assertRaises(urllib.error.HTTPError) as denied:
                        urllib.request.urlopen(f"http://127.0.0.1:{main_port}/metrics", timeout=5)
                    error = denied.exception
                    self.assertEqual(error.code, 404)
                    body = error.read().decode("utf-8")
                    error.close()
                    self.assertNotIn("bazig_", body)

                    content_type, text = scrape(metrics_port)
                    self.assertTrue(content_type.startswith("text/plain; version=0.0.4"), content_type)
                    families = parse_prometheus(text)
                    self.assertEqual(sample_value(families, "bazig_http_requests_total", method="GET", route="getArticle", status="200"), 1)
                    self.assertEqual(sample_value(families, "bazig_http_requests_total", method="GET", route="/health/live", status="200"), 1)
                    self.assertEqual(sample_value(families, "bazig_http_requests_total", method="GET", route="-", status="404"), 2)
                    for (_, labels), _ in families["bazig_http_requests_total"]["samples"].items():
                        self.assertNotIn("/articles/1", dict(labels).values())
                    self.assertEqual(families["bazig_http_request_duration_seconds"]["type"], "histogram")
                    self.assertEqual(families["bazig_db_pool_connections"]["type"], "gauge")
                    self.assertTrue(any(dict(labels).get("pool") == "services" for (_, labels) in families["bazig_db_pool_connections"]["samples"]))
                    self.assertGreaterEqual(
                        sum(value for (_, labels), value in families["bazig_db_queries_total"]["samples"].items() if dict(labels).get("dialect") == "sqlite" and dict(labels).get("result") == "ok"),
                        1,
                    )
                    self.assertIn("bazig_db_query_duration_seconds", families)
                    self.assertEqual(sample_value(families, "bazig_queue_depth", queue="media", state="pending"), 0)
                    self.assertIn("bazig_queue_job_outcomes_total", families)
                    self.assertEqual(sample_value(families, "bazig_sse_streams", route="notifications.stream"), 0)

                    stream = socket.create_connection(("127.0.0.1", main_port), timeout=5)
                    try:
                        stream.sendall(b"GET /notifications/stream HTTP/1.1\r\nHost: test\r\n\r\n")
                        self.assertIn(b"200 OK", stream.recv(4096))
                        deadline = time.time() + 5
                        while True:
                            _, text = scrape(metrics_port)
                            families = parse_prometheus(text)
                            if sample_value(families, "bazig_sse_streams", route="notifications.stream") == 1:
                                break
                            if time.time() > deadline:
                                self.fail("SSE stream gauge did not reach 1")
                            time.sleep(0.05)
                    finally:
                        stream.close()
                    deadline = time.time() + 5
                    while True:
                        _, text = scrape(metrics_port)
                        families = parse_prometheus(text)
                        if sample_value(families, "bazig_sse_streams", route="notifications.stream") == 0:
                            break
                        if time.time() > deadline:
                            self.fail("SSE stream gauge did not return to 0")
                        time.sleep(0.05)
                finally:
                    server.stdin.close()
                    try:
                        server.wait(timeout=30)
                    except subprocess.TimeoutExpired:
                        server.kill()
                        raise


if __name__ == "__main__":
    unittest.main()
