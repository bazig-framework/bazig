from pathlib import Path
import json
import os
import queue
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
import unittest
import zlib


ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "zig-out/bin" / ("bazig.exe" if os.name == "nt" else "bazig")
REAL_VITE = Path(os.environ.get("BAZIG_REAL_VITE", ROOT / ".zig-cache/vite/node_modules/vite/bin/vite.js"))


def free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def port_closed(port: int, timeout: float = 5.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with socket.socket() as sock:
            sock.settimeout(0.2)
            if sock.connect_ex(("127.0.0.1", port)) != 0:
                return True
        time.sleep(0.05)
    return False


def http_get(url: str, timeout: float = 5.0):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as res:
            return res.status, dict(res.headers.items()), res.read().decode("utf-8")
    except urllib.error.HTTPError as err:
        return err.code, dict(err.headers.items()), err.read().decode("utf-8")


def path_without_node() -> str:
    kept = []
    for entry in os.environ.get("PATH", "").split(os.pathsep):
        if not entry:
            continue
        p = Path(entry)
        has_node = (p / ("node.exe" if os.name == "nt" else "node")).exists()
        has_zig = (p / ("zig.exe" if os.name == "nt" else "zig")).exists()
        if has_node and not has_zig:
            continue
        kept.append(entry)
    return os.pathsep.join(kept)


def start_line_reader(proc: subprocess.Popen):
    events = queue.Queue()

    def read_output():
        for line in proc.stdout:
            events.put(line.rstrip("\r\n"))
        events.put(None)

    thread = threading.Thread(target=read_output, daemon=True)
    thread.start()
    return events, thread


def wait_for_line(test: unittest.TestCase, events: queue.Queue, predicate, desc: str, timeout: float = 90.0):
    seen = []
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            test.fail(f"Timed out waiting for {desc}. Seen:\n" + "\n".join(seen))
        try:
            line = events.get(timeout=min(remaining, 1.0))
        except queue.Empty:
            continue
        if line is None:
            test.fail(f"Process exited before {desc}. Seen:\n" + "\n".join(seen))
        seen.append(line)
        if predicate(line):
            return line


def write_zon(app_dir: Path, name: str):
    rel = os.path.relpath(ROOT, app_dir).replace("\\", "/")
    fp = (zlib.crc32(name.encode("utf-8")) << 32) | 0x12345678
    (app_dir / "build.zig.zon").write_text(f"""\
.{{
    .name = .{name},
    .version = "0.0.0",
    .fingerprint = 0x{fp:016x},
    .minimum_zig_version = "0.17.1",
    .dependencies = .{{ .bazig = .{{ .path = "{rel}" }} }},
    .paths = .{{""}},
}}
""", encoding="utf-8")


FAKE_VITE_JS = r"""
const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");

const args = process.argv.slice(2);
if (args[0] === "build") {
  if (process.env.FAKE_VITE_BAD_MANIFEST === "1") {
    fs.mkdirSync(path.join("public", "build", ".vite"), { recursive: true });
    fs.writeFileSync(path.join("public", "build", ".vite", "manifest.json"), "{ invalid json");
    process.exit(0);
  }
  const out = path.join("public", "build");
  fs.mkdirSync(path.join(out, "assets"), { recursive: true });
  fs.mkdirSync(path.join(out, ".vite"), { recursive: true });
  const appJs = fs.existsSync("resources/js/app.ts") ? fs.readFileSync("resources/js/app.ts", "utf8") : "console.log('app');";
  const appCss = fs.existsSync("resources/css/app.css") ? fs.readFileSync("resources/css/app.css", "utf8") : "body{margin:0}";
  fs.writeFileSync(path.join(out, "assets", "app-1111aaaa.js"), appJs);
  fs.writeFileSync(path.join(out, "assets", "shared-2222bbbb.js"), "export const shared = 1;\n");
  fs.writeFileSync(path.join(out, "assets", "app-3333cccc.css"), appCss);
  fs.writeFileSync(path.join(out, "assets", "shared-4444dddd.css"), ".shared{display:block}\n");
  fs.writeFileSync(path.join(out, "assets", "logo-5555eeee.svg"), "<svg/>");
  const manifest = {
    "resources/js/app.ts": {
      file: "assets/app-1111aaaa.js",
      src: "resources/js/app.ts",
      isEntry: true,
      imports: ["_shared-2222bbbb.js"],
      css: ["assets/app-3333cccc.css"],
      assets: ["assets/logo-5555eeee.svg"],
    },
    "_shared-2222bbbb.js": {
      file: "assets/shared-2222bbbb.js",
      css: ["assets/shared-4444dddd.css"],
    },
  };
  fs.writeFileSync(path.join(out, ".vite", "manifest.json"), JSON.stringify(manifest, null, 2));
  console.log("fake-vite built public/build");
  process.exit(0);
}

if (process.env.FAKE_VITE_FAIL === "1") {
  console.error("fake-vite forced crash");
  process.exit(2);
}

let host = "127.0.0.1";
let port = 5173;
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--host" && args[i + 1]) host = args[++i];
  if (args[i] === "--port" && args[i + 1]) port = Number(args[++i]);
}
const backend = process.env.BAZIG_BACKEND_URL || "";

const server = http.createServer((req, res) => {
  if (req.url === "/@vite/client") {
    res.writeHead(200, { "content-type": "text/javascript; charset=utf-8" });
    res.end("// vite hmr client\n");
    return;
  }
  if (req.url && req.url.startsWith("/api/") && backend) {
    const target = new URL(req.url, backend);
    const proxy = http.request(target, { method: req.method, headers: req.headers }, (up) => {
      res.writeHead(up.statusCode || 502, up.headers);
      up.pipe(res);
    });
    proxy.on("error", (err) => {
      res.writeHead(502, { "content-type": "text/plain" });
      res.end("proxy error: " + err.message);
    });
    req.pipe(proxy);
    return;
  }
  if (req.url === "/" && fs.existsSync("index.html")) {
    res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
    res.end(fs.readFileSync("index.html", "utf8"));
    return;
  }
  const rel = (req.url || "").replace(/^\/+/, "");
  if (rel && !rel.includes("..") && fs.existsSync(rel) && fs.statSync(rel).isFile()) {
    const type = rel.endsWith(".css") ? "text/css; charset=utf-8" : "text/javascript; charset=utf-8";
    res.writeHead(200, { "content-type": type, "access-control-allow-origin": "*" });
    res.end(fs.readFileSync(rel, "utf8"));
    return;
  }
  res.writeHead(404);
  res.end("not found");
});

process.stdin.resume();
process.stdin.on("end", () => server.close(() => process.exit(0)));
server.listen(port, host, () => {
  console.log(`Local: http://${host}:${port}/`);
});
"""


class FrontendTooling(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="frontend tests ")
        self.addCleanup(temp.cleanup)
        self.tmp = Path(temp.name)

    def write_native_app(self, app: Path):
        app.mkdir(parents=True, exist_ok=True)
        write_zon(app, "native_app")
        (app / "resources/views").mkdir(parents=True, exist_ok=True)
        (app / "resources/css").mkdir(parents=True, exist_ok=True)
        (app / "src").mkdir(parents=True, exist_ok=True)
        (app / ".env").write_text("APP_HOST=127.0.0.1\nAPP_PORT=0\nAPP_ENV=development\n", encoding="utf-8")
        (app / "resources/views/home.bz.html").write_text("<h1>Hello {{ name }}</h1>", encoding="utf-8")
        (app / "resources/css/app.css").write_text("body{color:#111}", encoding="utf-8")
        (app / "build.zig").write_text("""\
const std = @import("std");
const bazig = @import("bazig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize });
    const views = bazig.views(b, dep);
    const home = views.compile(b.path("resources/views/home.bz.html"));
    const exe = b.addExecutable(.{
        .name = "bazig-app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig", .module = dep.module("bazig") },
                .{ .name = "bazig_assets", .module = dep.module("bazig_assets") },
                .{ .name = "bazig_view", .module = dep.module("bazig_view") },
                .{ .name = "home", .module = home },
            },
        }),
    });
    b.installArtifact(exe);
}
""", encoding="utf-8")
        (app / "src/main.zig").write_text("""\
const std = @import("std");
const bazig = @import("bazig");
const assets = @import("bazig_assets");
const home = @import("home");

const State = struct {
    reload: assets.DevReload,
    mount: ?assets.Mount = null,
    manifest: ?assets.Manifest = null,
    pub_dir: ?std.Io.Dir = null,

    fn index(ctx: *bazig.Context) !void {
        const st = try ctx.service(State);
        var buf: [4096]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        try out.writeAll("<!doctype html><html><head>");
        if (st.mount) |m| try m.resolver.stylesheet(&out, "css/app.css");
        try st.reload.script(&out);
        try out.writeAll("</head><body>");
        try home.render(&out, .{ .name = "Bazig" });
        try out.writeAll("</body></html>");
        try ctx.html(out.buffered());
    }

    fn serveAsset(ctx: *bazig.Context) !void {
        const st = try ctx.service(State);
        if (st.mount) |m| return m.serve(ctx);
        ctx.status = .not_found;
        try ctx.text("missing");
    }
};

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, env.get("BAZIG_DEV_RELOAD") orelse "", "1");

    var state = State{ .reload = assets.DevReload.fromEnv(config, &env) };
    defer {
        if (state.manifest) |*m| m.deinit();
        if (state.pub_dir) |d| d.close(init.io);
    }

    if (std.Io.Dir.cwd().openDir(init.io, "public/build", .{})) |dir| {
        if (assets.read(init.gpa, init.io, dir, "manifest.json", assets.Manifest.max_bytes)) |json| {
            defer init.gpa.free(json);
            state.pub_dir = dir;
            state.manifest = try assets.Manifest.parse(init.gpa, json);
            state.mount = .{
                .resolver = .{ .manifest = &state.manifest.? },
                .source = .{ .directory = .{ .dir = dir, .allocator = init.gpa } },
            };
        } else |_| dir.close(init.io);
    } else |_| {}

    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try app.provide(&state);
    try app.get("/", State.index);
    if (state.mount) |m| try m.register(&app, State.serveAsset);
    _ = try state.reload.register(&app);
    app.finalize();

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    var out_buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    try out.interface.print("http://{f}\\n", .{server.address()});
    try out.interface.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = true });
}
""", encoding="utf-8")

    def write_vite_app(self, app: Path, spa: bool):
        app.mkdir(parents=True, exist_ok=True)
        write_zon(app, "vite_app")
        (app / "resources/views").mkdir(parents=True, exist_ok=True)
        (app / "resources/js").mkdir(parents=True, exist_ok=True)
        (app / "resources/css").mkdir(parents=True, exist_ok=True)
        (app / "src").mkdir(parents=True, exist_ok=True)
        (app / "package.json").write_text('{"name":"vite-app","private":true}\n', encoding="utf-8")
        (app / ".env").write_text("APP_HOST=127.0.0.1\nAPP_PORT=0\nAPP_ENV=development\n", encoding="utf-8")
        if spa:
            (app / "index.html").write_text(
                '<!doctype html><html><body><div id="app">SPA</div><script type="module" src="/resources/js/app.ts"></script></body></html>\n',
                encoding="utf-8",
            )
        (app / "resources/views/home.bz.html").write_text("<main>{{ greeting }}</main>", encoding="utf-8")
        (app / "resources/js/app.ts").write_text("export const version = 'v1';\n", encoding="utf-8")
        (app / "resources/css/app.css").write_text("body{background:#fff}\n", encoding="utf-8")
        (app / "build.zig").write_text("""\
const std = @import("std");
const bazig = @import("bazig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("bazig", .{ .target = target, .optimize = optimize });
    const views = bazig.views(b, dep);
    const home = views.compile(b.path("resources/views/home.bz.html"));
    const exe = b.addExecutable(.{
        .name = "bazig-app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig", .module = dep.module("bazig") },
                .{ .name = "bazig_assets", .module = dep.module("bazig_assets") },
                .{ .name = "bazig_view", .module = dep.module("bazig_view") },
                .{ .name = "home", .module = home },
            },
        }),
    });
    b.installArtifact(exe);
}
""", encoding="utf-8")
        (app / "src/main.zig").write_text("""\
const std = @import("std");
const bazig = @import("bazig");
const assets = @import("bazig_assets");
const home = @import("home");

const State = struct {
    reload: assets.DevReload,
    vite: ?assets.Vite = null,
    vite_mount: ?assets.ViteMount = null,
    vite_manifest: ?assets.ViteManifest = null,
    pub_dir: ?std.Io.Dir = null,

    fn index(ctx: *bazig.Context) !void {
        const st = try ctx.service(State);
        var buf: [8192]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        try out.writeAll("<!doctype html><html><head>");
        if (st.vite) |v| try v.tags(&out, &.{"resources/js/app.ts"});
        try st.reload.script(&out);
        try out.writeAll("</head><body>");
        try home.render(&out, .{ .greeting = "Welcome" });
        try out.writeAll("</body></html>");
        try ctx.html(out.buffered());
    }

    fn ping(ctx: *bazig.Context) !void {
        try ctx.json(.{ .reply = "pong-v1" });
    }

    fn serveAsset(ctx: *bazig.Context) !void {
        const st = try ctx.service(State);
        if (st.vite_mount) |m| return m.serve(ctx);
        ctx.status = .not_found;
        try ctx.text("missing");
    }
};

pub fn main(init: std.process.Init) !void {
    var env = try bazig.Config.loadEnv(init);
    defer env.deinit();
    var config = try bazig.Config.fromEnv(&env);
    config.reuse_address = @import("builtin").os.tag == .linux and
        std.mem.eql(u8, env.get("BAZIG_DEV_RELOAD") orelse "", "1");

    var state = State{ .reload = assets.DevReload.fromEnv(config, &env) };
    defer {
        if (state.vite_manifest) |*m| m.deinit();
        if (state.pub_dir) |d| d.close(init.io);
    }

    if (std.Io.Dir.cwd().openDir(init.io, "public/build", .{})) |dir| {
        if (assets.ViteManifest.load(init.gpa, init.io, dir, assets.ViteManifest.max_bytes)) |manifest| {
            state.pub_dir = dir;
            state.vite_manifest = manifest;
            state.vite_mount = .{
                .manifest = &state.vite_manifest.?,
                .source = .{ .directory = .{ .dir = dir, .allocator = init.gpa } },
            };
        } else |_| dir.close(init.io);
    } else |_| {}

    const manifest_ptr: ?*const assets.ViteManifest = if (state.vite_manifest) |*m| m else null;
    if (assets.Vite.init(config, manifest_ptr, env.get("BAZIG_VITE_URL"))) |v| {
        state.vite = v;
    } else |_| {}

    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try app.provide(&state);
    try app.get("/", State.index);
    try app.get("/api/ping", State.ping);
    if (state.vite_mount) |m| try m.register(&app, State.serveAsset);
    _ = try state.reload.register(&app);
    app.finalize();

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    var out_buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    try out.interface.print("http://{f}\\n", .{server.address()});
    try out.interface.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = true });
}
""", encoding="utf-8")

    def test_node_free_serve_reload_and_release_build(self):
        app = self.tmp / "native"
        self.write_native_app(app)
        env = dict(os.environ, PATH=path_without_node())

        with subprocess.Popen(
            [CLI, "serve"], cwd=app, env=env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as proc:
            events, reader = start_line_reader(proc)
            try:
                base = wait_for_line(self, events, lambda l: l.startswith("http://127.0.0.1:"), "initial URL")
                port = int(base.rsplit(":", 1)[1])

                status, _, html = http_get(base + "/")
                self.assertEqual(status, 200)
                self.assertIn("<h1>Hello Bazig</h1>", html)
                self.assertIn('<script defer src="/__bazig/reload.js"></script>', html)

                status, headers, tok1 = http_get(base + "/__bazig/reload")
                self.assertEqual(status, 200)
                self.assertEqual(headers.get("cache-control"), "no-store")
                status, _, script = http_get(base + "/__bazig/reload.js")
                self.assertEqual(status, 200)
                self.assertIn("location.reload()", script)

                tpl = app / "resources/views/home.bz.html"
                tpl.write_text("<h1>Updated {{ name }}</h1>", encoding="utf-8")
                base2 = wait_for_line(self, events, lambda l: l.startswith("http://127.0.0.1:"), "rebuilt URL")
                status, _, html2 = http_get(base2 + "/")
                self.assertEqual(status, 200)
                self.assertIn("<h1>Updated Bazig</h1>", html2)
                status, _, tok2 = http_get(base2 + "/__bazig/reload")
                self.assertEqual(status, 200)
                self.assertNotEqual(tok1, tok2)

                tpl.write_text("<h1>@if (name) { unclosed</h1>", encoding="utf-8")
                wait_for_line(self, events, lambda l: "bazig: build failed" in l, "build failure")
                status, _, still_ok = http_get(base2 + "/")
                self.assertEqual(status, 200)
                self.assertIn("<h1>Updated Bazig</h1>", still_ok)
                status, _, tok_still = http_get(base2 + "/__bazig/reload")
                self.assertEqual(tok_still, tok2)

                tpl.write_text("<h1>Recovered {{ name }}</h1>", encoding="utf-8")
                base3 = wait_for_line(self, events, lambda l: l.startswith("http://127.0.0.1:"), "recovered URL")
                status, _, html3 = http_get(base3 + "/")
                self.assertIn("<h1>Recovered Bazig</h1>", html3)
                _, _, tok3 = http_get(base3 + "/__bazig/reload")
                self.assertNotEqual(tok2, tok3)
                port = int(base3.rsplit(":", 1)[1])
            finally:
                proc.stdin.close()
                proc.wait(timeout=30)
                reader.join(timeout=5)
                proc.stdout.close()
            self.assertEqual(proc.returncode, 0)
            self.assertTrue(port_closed(port))

        # Another tool's package.json does not make this a Vite project.
        (app / "package.json").write_text('{"private":true,"devDependencies":{"playwright":"1.66.1"}}\n', encoding="utf-8")
        res = subprocess.run(
            [CLI, "build", "--release", "--prefix=zig-out/release"],
            cwd=app, env=env, capture_output=True, text=True, timeout=180,
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        release_dir = app / "zig-out/release"
        exe = release_dir / "bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
        self.assertTrue(exe.is_file())
        manifest_file = release_dir / "public/build/manifest.json"
        self.assertTrue(manifest_file.is_file())
        manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
        self.assertIn("css/app.css", manifest)

        prod_env = dict(env, APP_ENV="production", APP_PORT="0", BAZIG_DEV_RELOAD="1", BAZIG_DEV_TOKEN="spoofed")
        with subprocess.Popen(
            [exe], cwd=release_dir, env=prod_env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        ) as prod:
            try:
                prod_url = prod.stdout.readline().strip()
                status, _, html = http_get(prod_url + "/")
                self.assertEqual(status, 200)
                self.assertIn(f"/build/{manifest['css/app.css']}", html)
                self.assertNotIn("/__bazig/reload", html)
                self.assertEqual(http_get(prod_url + "/__bazig/reload")[0], 404)
                self.assertEqual(http_get(prod_url + "/__bazig/reload.js")[0], 404)
                self.assertEqual(http_get(prod_url + "/build/manifest.json")[0], 404)
                css_status, css_headers, css_body = http_get(prod_url + f"/build/{manifest['css/app.css']}")
                self.assertEqual(css_status, 200)
                self.assertEqual(css_body, "body{color:#111}")
                self.assertEqual(css_headers.get("cache-control"), "public, max-age=31536000, immutable")
            finally:
                prod.stdin.close()
                prod.wait(timeout=30)
            self.assertEqual(prod.returncode, 0)

    def test_serve_client_regeneration_q181(self):
        app = self.tmp / "client-regen"
        app.mkdir(parents=True, exist_ok=True)
        write_zon(app, "client_regen")
        (app / "src").mkdir(parents=True, exist_ok=True)
        (app / ".env").write_text("APP_HOST=127.0.0.1\nAPP_PORT=0\nAPP_ENV=development\n", encoding="utf-8")
        (app / "build.zig").write_text("""\
const std = @import("std");
const bazig = @import("bazig");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("bazig", .{});
    const gen = bazig.openapi(b, dep);
    const contracts = b.createModule(.{ .root_source_file = b.path("src/api.zig") });
    gen.clientSteps(contracts, "resources/js/generated/api.ts");
    const exe = b.addExecutable(.{
        .name = "bazig-app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "bazig", .module = dep.module("bazig") }},
        }),
    });
    b.installArtifact(exe);
}
""", encoding="utf-8")
        api_file = app / "src/api.zig"
        api_file.write_text("""\
const bazig = @import("bazig");
pub const Ping = struct { ok: bool };
pub const ping = bazig.Contract(.{
    .id = "ping",
    .method = .GET,
    .path = "/api/ping",
    .responses = union(enum) { ok: Ping },
});
pub const openapi = .{ .info = .{ .title = "Demo", .version = "1.0.0" }, .contracts = .{ping} };
""", encoding="utf-8")
        (app / "src/main.zig").write_text("""\
const std = @import("std");
const bazig = @import("bazig");
const api = @import("api.zig");

fn handlePing(_: *bazig.Context, _: api.ping.Input) !api.ping.Response {
    return .{ .ok = .{ .ok = true } };
}

pub fn main(init: std.process.Init) !void {
    const config = try bazig.Config.load(init);
    var app = try bazig.Application.init(init.gpa, config);
    defer app.deinit();
    try app.operation(api.ping, handlePing);
    app.finalize();
    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    var buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buf);
    try out.interface.print("http://{f}\\n", .{server.address()});
    try out.interface.flush();
    try bazig.shutdown.wait(init.io, .{ .stdin = true });
}
""", encoding="utf-8")

        generated = app / "resources/js/generated/api.ts"
        with subprocess.Popen(
            [CLI, "serve", "--client"], cwd=app, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as proc:
            events, reader = start_line_reader(proc)
            try:
                wait_for_line(self, events, lambda l: l.startswith("http://127.0.0.1:"), "initial client URL")
                self.assertTrue(generated.is_file())
                first_client = generated.read_text(encoding="utf-8")
                self.assertIn("ping: (", first_client)
                self.assertNotIn("greetingLabel:", first_client)

                api_file.write_text("""\
const bazig = @import("bazig");
pub const Ping = struct { ok: bool, greetingLabel: []const u8 = "up" };
pub const ping = bazig.Contract(.{
    .id = "ping",
    .method = .GET,
    .path = "/api/ping",
    .responses = union(enum) { ok: Ping },
});
pub const openapi = .{ .info = .{ .title = "Demo", .version = "1.0.0" }, .contracts = .{ping} };
""", encoding="utf-8")
                wait_for_line(self, events, lambda l: l.startswith("http://127.0.0.1:"), "regenerated client URL")
                second_client = generated.read_text(encoding="utf-8")
                self.assertIn("greetingLabel:", second_client)
            finally:
                proc.stdin.close()
                proc.wait(timeout=30)
                reader.join(timeout=5)
                proc.stdout.close()
            self.assertEqual(proc.returncode, 0)

    def test_dev_backend_and_release_vite_manifest(self):
        app = self.tmp / "vite-backend"
        self.write_vite_app(app, spa=False)
        fake_vite = self.tmp / "fake-vite.js"
        fake_vite.write_text(FAKE_VITE_JS, encoding="utf-8")

        missing = subprocess.run([CLI, "dev"], cwd=app, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("npm install", missing.stdout + missing.stderr)
        self.assertFalse((app / "node_modules").exists())

        vite_port = free_port()
        env = dict(os.environ, BAZIG_VITE_BIN=str(fake_vite), VITE_PORT=str(vite_port))
        with subprocess.Popen(
            [CLI, "dev", "--backend"], cwd=app, env=env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as proc:
            events, reader = start_line_reader(proc)
            try:
                ready = wait_for_line(self, events, lambda l: l.startswith("bazig: ready at "), "dev ready banner")
                self.assertIn(f"(vite http://127.0.0.1:{vite_port})", ready)
                backend_url = ready.split("bazig: ready at ", 1)[1].split(" (", 1)[0]
                backend_port = int(backend_url.rsplit(":", 1)[1])

                status, _, html = http_get(backend_url + "/")
                self.assertEqual(status, 200)
                self.assertIn(f"http://127.0.0.1:{vite_port}/@vite/client", html)
                self.assertIn(f"http://127.0.0.1:{vite_port}/resources/js/app.ts", html)
                _, _, tok1 = http_get(backend_url + "/__bazig/reload")

                js_file = app / "resources/js/app.ts"
                js_file.write_text("export const version = 'v2-hmr';\n", encoding="utf-8")
                status, _, js_body = http_get(f"http://127.0.0.1:{vite_port}/resources/js/app.ts")
                self.assertEqual(status, 200)
                self.assertIn("v2-hmr", js_body)
                time.sleep(0.5)
                _, _, tok_after_js = http_get(backend_url + "/__bazig/reload")
                self.assertEqual(tok_after_js, tok1)

                tpl = app / "resources/views/home.bz.html"
                tpl.write_text("<main>Updated {{ greeting }}</main>", encoding="utf-8")
                wait_for_line(self, events, lambda l: l.startswith("[bazig] http://127.0.0.1:"), "rebuilt backend")
                _, _, html2 = http_get(backend_url + "/")
                self.assertIn("<main>Updated Welcome</main>", html2)
                _, _, tok2 = http_get(backend_url + "/__bazig/reload")
                self.assertNotEqual(tok2, tok1)
                self.assertEqual(http_get(f"http://127.0.0.1:{vite_port}/@vite/client")[0], 200)

                tpl.write_text("<main>@if (greeting) { broken</main>", encoding="utf-8")
                wait_for_line(self, events, lambda l: "build failed" in l, "failed rebuild log")
                self.assertIn("<main>Updated Welcome</main>", http_get(backend_url + "/")[2])
                self.assertEqual(http_get(f"http://127.0.0.1:{vite_port}/@vite/client")[0], 200)

                tpl.write_text("<main>Fixed {{ greeting }}</main>", encoding="utf-8")
                wait_for_line(self, events, lambda l: l.startswith("[bazig] http://127.0.0.1:"), "recovered backend")
                self.assertIn("<main>Fixed Welcome</main>", http_get(backend_url + "/")[2])
            finally:
                proc.stdin.close()
                proc.wait(timeout=30)
                reader.join(timeout=5)
                proc.stdout.close()
            self.assertEqual(proc.returncode, 0)
            self.assertTrue(port_closed(vite_port))
            self.assertTrue(port_closed(backend_port))

        bad = subprocess.run(
            [CLI, "build", "--release", "--prefix=zig-out/bad"],
            cwd=app, env=dict(env, FAKE_VITE_BAD_MANIFEST="1"), capture_output=True, text=True, timeout=120,
        )
        self.assertNotEqual(bad.returncode, 0)

        built = subprocess.run(
            [CLI, "build", "--release", "--prefix=zig-out/prod"],
            cwd=app, env=env, capture_output=True, text=True, timeout=180,
        )
        self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
        prod_dir = app / "zig-out/prod"
        exe = prod_dir / "bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
        prod_env = dict(os.environ, APP_ENV="production", APP_PORT="0", BAZIG_DEV_RELOAD="1", BAZIG_VITE_URL="http://127.0.0.1:5173")
        with subprocess.Popen(
            [exe], cwd=prod_dir, env=prod_env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        ) as prod:
            try:
                prod_url = prod.stdout.readline().strip()
                status, _, html = http_get(prod_url + "/")
                self.assertEqual(status, 200)
                self.assertNotIn("@vite/client", html)
                self.assertNotIn("5173", html)
                self.assertNotIn("/__bazig/reload", html)
                self.assertIn('<link rel="stylesheet" href="/build/assets/app-3333cccc.css">', html)
                self.assertIn('<link rel="stylesheet" href="/build/assets/shared-4444dddd.css">', html)
                self.assertIn('<link rel="modulepreload" href="/build/assets/shared-2222bbbb.js">', html)
                self.assertIn('<script type="module" src="/build/assets/app-1111aaaa.js"></script>', html)
                self.assertEqual(http_get(prod_url + "/__bazig/reload")[0], 404)
                self.assertEqual(http_get(prod_url + "/build/.vite/manifest.json")[0], 404)
                for asset_path in (
                    "/build/assets/app-1111aaaa.js",
                    "/build/assets/shared-2222bbbb.js",
                    "/build/assets/app-3333cccc.css",
                    "/build/assets/shared-4444dddd.css",
                    "/build/assets/logo-5555eeee.svg",
                ):
                    st, hdrs, _ = http_get(prod_url + asset_path)
                    self.assertEqual(st, 200, asset_path)
                    self.assertEqual(hdrs.get("cache-control"), "public, max-age=31536000, immutable")
            finally:
                prod.stdin.close()
                prod.wait(timeout=30)
            self.assertEqual(prod.returncode, 0)

    def test_dev_spa_proxy_crash_and_interrupted_startup(self):
        app = self.tmp / "vite-spa"
        self.write_vite_app(app, spa=True)
        fake_vite = self.tmp / "fake-vite.js"
        fake_vite.write_text(FAKE_VITE_JS, encoding="utf-8")

        vite_port = free_port()
        env = dict(os.environ, BAZIG_VITE_BIN=str(fake_vite), VITE_PORT=str(vite_port))

        with subprocess.Popen(
            [CLI, "dev"], cwd=app, env=env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as proc:
            events, reader = start_line_reader(proc)
            try:
                ready = wait_for_line(self, events, lambda l: l.startswith("bazig: ready at "), "SPA ready banner")
                self.assertIn(f"bazig: ready at http://127.0.0.1:{vite_port} (proxy -> http://127.0.0.1:", ready)
                backend_url = ready.split("proxy -> ", 1)[1].rstrip(")")
                backend_port = int(backend_url.rsplit(":", 1)[1])

                status, _, spa_html = http_get(f"http://127.0.0.1:{vite_port}/")
                self.assertEqual(status, 200)
                self.assertIn('<div id="app">SPA</div>', spa_html)

                status, _, api_json = http_get(f"http://127.0.0.1:{vite_port}/api/ping")
                self.assertEqual(status, 200)
                self.assertEqual(json.loads(api_json), {"reply": "pong-v1"})

                main_zig = app / "src/main.zig"
                main_zig.write_text(main_zig.read_text(encoding="utf-8").replace("pong-v1", "pong-v2"), encoding="utf-8")
                wait_for_line(self, events, lambda l: l.startswith("[bazig] http://127.0.0.1:"), "rebuilt SPA backend")
                status, _, api_json2 = http_get(f"http://127.0.0.1:{vite_port}/api/ping")
                self.assertEqual(status, 200)
                self.assertEqual(json.loads(api_json2), {"reply": "pong-v2"})
            finally:
                proc.stdin.close()
                proc.wait(timeout=30)
                reader.join(timeout=5)
                proc.stdout.close()
            self.assertEqual(proc.returncode, 0)
            self.assertTrue(port_closed(vite_port))
            self.assertTrue(port_closed(backend_port))

        crash_env = dict(env, FAKE_VITE_FAIL="1")
        with subprocess.Popen(
            [CLI, "dev", "--spa"], cwd=app, env=crash_env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as proc:
            events, reader = start_line_reader(proc)
            try:
                proc.wait(timeout=60)
                reader.join(timeout=5)
                lines = []
                while not events.empty():
                    item = events.get_nowait()
                    if item is not None:
                        lines.append(item)
                out = "\n".join(lines)
            except subprocess.TimeoutExpired:
                proc.kill()
                raise
            finally:
                proc.stdin.close()
                proc.stdout.close()
            self.assertNotEqual(proc.returncode, 0, out)
            self.assertIn("vite stopped", out)
            self.assertNotIn("INVALID_HANDLE", out)

        shutil.rmtree(app / ".zig-cache", ignore_errors=True)
        start = time.monotonic()
        with subprocess.Popen(
            [CLI, "dev", "--spa"], cwd=app, env=env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as proc:
            time.sleep(0.15)
            proc.stdin.close()
            proc.wait(timeout=20)
            proc.stdout.close()
        self.assertLess(time.monotonic() - start, 15.0)
        self.assertTrue(port_closed(vite_port))

    def test_real_vite_dev_and_build(self):
        if not REAL_VITE.is_file():
            self.skipTest(f"Install pinned Vite into {REAL_VITE.parents[3]} to run real Vite verification")
        app = self.tmp / "real-vite"
        self.write_vite_app(app, spa=False)
        (app / "package.json").write_text('{"name":"real-vite","private":true,"type":"module"}\n', encoding="utf-8")
        (app / "vite.config.mjs").write_text("""\
export default ({ command }) => ({
  base: command === "build" ? "/build/" : "/",
  build: {
    outDir: "public/build",
    manifest: true,
    rollupOptions: {
      input: "resources/js/app.ts",
    },
  },
});
""", encoding="utf-8")
        (app / "resources/js/helper.ts").write_text("export const label = 'from-helper';\n", encoding="utf-8")
        (app / "resources/js/app.ts").write_text(
            "import '../css/app.css';\nimport { label } from './helper.ts';\nconsole.log(label);\n",
            encoding="utf-8",
        )
        vite_port = free_port()
        env = dict(os.environ, BAZIG_VITE_BIN=str(REAL_VITE), VITE_PORT=str(vite_port))

        with subprocess.Popen(
            [CLI, "dev", "--backend"], cwd=app, env=env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        ) as proc:
            events, reader = start_line_reader(proc)
            try:
                ready = wait_for_line(self, events, lambda l: l.startswith("bazig: ready at "), "real Vite ready")
                backend_url = ready.split("bazig: ready at ", 1)[1].split(" (", 1)[0]
                backend_port = int(backend_url.rsplit(":", 1)[1])

                status, _, html = http_get(backend_url + "/")
                self.assertEqual(status, 200)
                self.assertIn(f"http://127.0.0.1:{vite_port}/@vite/client", html)
                st_client, _, client_js = http_get(f"http://127.0.0.1:{vite_port}/build/@vite/client")
                if st_client == 404:
                    st_client, _, client_js = http_get(f"http://127.0.0.1:{vite_port}/@vite/client")
                self.assertEqual(st_client, 200)
                self.assertIn("vite", client_js.lower())
            finally:
                proc.stdin.close()
                proc.wait(timeout=30)
                reader.join(timeout=5)
                proc.stdout.close()
            self.assertEqual(proc.returncode, 0)
            self.assertTrue(port_closed(vite_port))
            self.assertTrue(port_closed(backend_port))

        built = subprocess.run(
            [CLI, "build", "--release", "--prefix=zig-out/real-prod"],
            cwd=app, env=env, capture_output=True, text=True, timeout=180,
        )
        self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
        prod_dir = app / "zig-out/real-prod"
        manifest_path = prod_dir / "public/build/.vite/manifest.json"
        self.assertTrue(manifest_path.is_file())
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        entry = manifest["resources/js/app.ts"]
        self.assertTrue(entry["file"].startswith("assets/"))
        self.assertTrue(len(entry.get("css", [])) >= 1)

        exe = prod_dir / "bin" / ("bazig-app.exe" if os.name == "nt" else "bazig-app")
        prod_env = dict(os.environ, APP_ENV="production", APP_PORT="0")
        with subprocess.Popen(
            [exe], cwd=prod_dir, env=prod_env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        ) as prod:
            try:
                prod_url = prod.stdout.readline().strip()
                status, _, html = http_get(prod_url + "/")
                self.assertEqual(status, 200)
                self.assertIn(f"/build/{entry['file']}", html)
                self.assertIn(f"/build/{entry['css'][0]}", html)
                self.assertNotIn("@vite/client", html)
                self.assertEqual(http_get(prod_url + f"/build/{entry['file']}")[0], 200)
                self.assertEqual(http_get(prod_url + f"/build/{entry['css'][0]}")[0], 200)
                self.assertEqual(http_get(prod_url + "/build/.vite/manifest.json")[0], 404)
            finally:
                prod.stdin.close()
                prod.wait(timeout=30)
            self.assertEqual(prod.returncode, 0)


if __name__ == "__main__":
    unittest.main()
