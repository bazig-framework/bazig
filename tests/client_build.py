from pathlib import Path
import json
import os
import shutil
import socket
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "zig-out/bin" / ("bazig.exe" if os.name == "nt" else "bazig")
TSC = Path(os.environ.get("BAZIG_TSC", ROOT / ".zig-cache/typescript/node_modules/typescript/bin/tsc"))
STRICT = ["--strict", "--noEmit", "--target", "es2022", "--module", "esnext", "--moduleResolution", "bundler",
          "--lib", "es2022,dom,dom.iterable", "--allowImportingTsExtensions", "--noUnusedLocals", "--noUnusedParameters",
          "--isolatedModules", "--verbatimModuleSyntax", "--erasableSyntaxOnly", "--exactOptionalPropertyTypes",
          "--noUncheckedIndexedAccess", "--skipLibCheck"]

BUILD = """\
const std = @import("std");
const bazig = @import("bazig");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("bazig", .{});
    const generator = bazig.openapi(b, dep);
    const contracts = b.createModule(.{ .root_source_file = b.path("src/api.zig") });
    generator.steps(contracts, "openapi.json");
    generator.clientSteps(contracts, "web/api.ts");
    b.installArtifact(b.addExecutable(.{ .name = "server", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "bazig", .module = dep.module("bazig") }},
    }) }));
}
"""

API = """\
const bazig = @import("bazig");
const ProblemDetails = bazig.contract.ProblemDetails;

pub const Post = struct { id: u32, title: []const u8, viewer: ?[]const u8, verbose: bool };
pub const NewPost = struct {
    title: []const u8,
    rating: u8 = 3,

    pub const rules = .{ .title = .{ .required = true, .min = 2 } };
};
pub const Tag = struct { name: []const u8 };
pub const Login = struct { email: []const u8, remember: bool = false };
pub const PhotoFields = struct { caption: []const u8 = "" };
pub const Photo = struct { caption: []const u8, filename: []const u8, size: u64 };

pub const show_post = bazig.Contract(.{
    .id = "showPost",
    .method = .GET,
    .path = "/posts/:id",
    .params = struct { id: u32 },
    .query = struct { verbose: bool = false },
    .responses = union(enum) { ok: Post, not_found: ProblemDetails },
});
pub const create_post = bazig.Contract(.{
    .id = "createPost",
    .method = .POST,
    .path = "/posts",
    .body = .{ .json = NewPost },
    .responses = union(enum) { created: Post },
});
pub const show_tag = bazig.Contract(.{
    .id = "showTag",
    .method = .GET,
    .path = "/tags/:name",
    .params = struct { name: []const u8 },
    .responses = union(enum) { ok: Tag },
});
pub const sign_in = bazig.Contract(.{
    .id = "signIn",
    .method = .POST,
    .path = "/session",
    .body = .{ .form = Login },
    .responses = union(enum) { see_other: void, forbidden: ProblemDetails },
});
pub const upload_photo = bazig.Contract(.{
    .id = "uploadPhoto",
    .method = .POST,
    .path = "/photos",
    .body = .{ .multipart = PhotoFields },
    .responses = union(enum) { created: Photo },
});
pub const export_posts = bazig.Contract(.{
    .id = "exportPosts",
    .method = .GET,
    .path = "/exports/posts.csv",
    .responses = union(enum) { ok: bazig.contract.Binary("text/csv") },
});
// Served by untyped routes that break these declarations.
pub const legacy_post = bazig.Contract(.{ .id = "legacyPost", .method = .GET, .path = "/legacy", .responses = union(enum) { ok: Post } });
pub const teapot = bazig.Contract(.{ .id = "teapot", .method = .GET, .path = "/teapot", .responses = union(enum) { ok: Post } });
EXTRA
pub const openapi = .{
    .info = .{ .title = "Client", .version = "1.0.0" },
    .contracts = .{ show_post, create_post, show_tag, sign_in, upload_photo, export_posts, legacy_post, teapot CONTRACTS },
};
"""

MAIN = """\
const std = @import("std");
const bazig = @import("bazig");
const api = @import("api.zig");

pub fn main(init: std.process.Init) !void {
    var app = try bazig.Application.init(init.gpa, try bazig.Config.fromEnv(init.environ_map));
    defer app.deinit();
    try app.operation(api.show_post, showPost);
    try app.operation(api.create_post, createPost);
    try app.operation(api.show_tag, showTag);
    try app.operation(api.sign_in, signIn);
    try app.uploadOperation(api.upload_photo, .{ .max_bytes = 1 << 20, .temp_dir = "uploads" }, uploadPhoto);
    try app.operation(api.export_posts, exportPosts);
    try app.get("/legacy", legacy);
    try app.get("/teapot", teapot);
    app.finalize();

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    var output: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &output);
    try stdout.interface.print("http://{f}\\n", .{server.address()});
    try stdout.interface.flush();
    var buffer: [64]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    _ = input.interface.takeByte() catch {};
}

fn showPost(ctx: *bazig.Context, in: api.show_post.Input) !api.show_post.Response {
    if (in.params.id != 1) return .{ .not_found = .{ .detail = "No such post" } };
    return .{ .ok = .{ .id = 1, .title = "Hello", .viewer = ctx.header("authorization"), .verbose = in.query.verbose } };
}

fn createPost(_: *bazig.Context, in: api.create_post.Input) !api.create_post.Response {
    return .{ .created = .{ .id = 2, .title = in.body.title, .viewer = null, .verbose = in.body.rating == 3 } };
}

fn showTag(_: *bazig.Context, in: api.show_tag.Input) !api.show_tag.Response {
    return .{ .ok = .{ .name = in.params.name } };
}

fn signIn(ctx: *bazig.Context, in: api.sign_in.Input) !api.sign_in.Response {
    const token = ctx.header("x-csrf-token") orelse "";
    if (!std.mem.eql(u8, token, "t0k") or !in.body.remember) return .{ .forbidden = .{ .detail = "Rejected" } };
    return .{ .see_other = {} };
}

fn uploadPhoto(_: *bazig.Context, in: api.upload_photo.Input) !api.upload_photo.Response {
    const file = in.body.file orelse return error.MissingFile;
    return .{ .created = .{ .caption = in.body.fields.caption, .filename = file.filename, .size = file.size } };
}

fn exportPosts(_: *bazig.Context, _: api.export_posts.Input) !api.export_posts.Response {
    return .{ .ok = .{ .bytes = "id,title\\n1,Hello\\n" } };
}

fn legacy(ctx: *bazig.Context) !void {
    try ctx.text("<p>moved</p>");
}

fn teapot(ctx: *bazig.Context) !void {
    ctx.status = .teapot;
    try ctx.text("short and stout");
}
"""

RUN = """\
import { ClientError, createClient, unwrap } from "./api.ts";

declare const process: { argv: string[] };
const [base, closed] = process.argv.slice(2) as [string, string];
const api = createClient({
  baseUrl: base + "/",
  csrf: { token: () => "t0k" },
  onRequest: (request) => { request.headers.set("authorization", "Bearer abc"); },
});
const out: Record<string, unknown> = {};

const shown = await api.showPost({ params: { id: 1 }, query: { verbose: true } });
out.success = shown.ok ? [shown.status, shown.data] : shown.kind;
const missing = await api.showPost({ params: { id: 9 } });
out.notFound = missing.kind === "error" ? [missing.status, missing.data.detail] : missing.kind;
const invalid = await api.createPost({ body: { title: "x" } });
out.invalid = invalid.kind === "error" ? [invalid.status, invalid.data.errors?.[0]?.field, invalid.data.errors?.[0]?.code] : invalid.kind;
out.created = await unwrap(api.createPost({ body: { title: "Zig" } }));
out.tag = (await unwrap(api.showTag({ params: { name: "a b/c?" } }))).name;
const signed = await api.signIn({ body: { email: "ada@example.com", remember: true } });
out.signIn = signed.kind === "success" ? signed.status : signed.kind;
const refused = await createClient({ baseUrl: base }).signIn({ body: { email: "ada@example.com", remember: true } });
out.noCsrf = refused.kind === "error" ? refused.status : refused.kind;
const blob = new Blob(["12345"], { type: "image/png" });
out.photo = await unwrap(api.uploadPhoto({ body: { fields: { caption: "Sea" }, file: { field: "image", blob, filename: "sea.png" } } }));
out.csv = await (await unwrap(api.exportPosts())).text();
const legacy = await api.legacyPost();
out.legacy = legacy.kind === "unexpected" ? [legacy.status, String(legacy.error)] : legacy.kind;
const teapot = await api.teapot();
out.teapot = teapot.kind === "unexpected" ? teapot.status : teapot.kind;
out.transport = (await createClient({ baseUrl: "http://127.0.0.1:" + closed }).teapot()).kind;
const aborted = new AbortController();
aborted.abort();
out.preAborted = (await api.showPost({ params: { id: 1 } }, { signal: aborted.signal })).kind;
const later = new AbortController();
const pending = api.showPost({ params: { id: 1 } }, { signal: later.signal });
later.abort();
out.aborted = (await pending).kind;
try {
  await unwrap(api.showPost({ params: { id: 9 } }));
} catch (error) {
  out.thrown = error instanceof ClientError ? [error.message, error.result.kind] : String(error);
}
console.log(JSON.stringify(out));
"""

USE = """\
import { createClient, unwrap, type Post, type ShowPostResult } from "./api.ts";

const api = createClient();
export async function check(): Promise<string> {
  const r: ShowPostResult = await api.showPost({ params: { id: 1 } });
  if (r.ok) {
    const post: Post = r.data;
    const status: 200 = r.status;
    return post.title + status;
  }
  if (r.kind === "error") {
    const status: 400 | 404 | 422 = r.status;
    return (r.data.detail ?? "") + status;
  }
  return (await unwrap(api.showTag({ params: { name: "x" } }))).name;
}
"""

WRONG = [
    'api.showPost({ params: { id: "1" } });',
    "api.showPost({});",
    "api.createPost({ body: { rating: 3 } });",
    "api.removed();",
    "export const data = async () => (await api.showPost({ params: { id: 1 } })).data;",
    "export const s = async () => { const r = await api.showPost({ params: { id: 1 } }); if (r.ok) { const n: 404 = r.status; return n; } return 0; };",
    'api.signIn({ body: { email: "a", remember: "yes" } });',
    'api.uploadPhoto({ body: { fields: {}, file: { field: "f", blob: "x" } } });',
]


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class ClientBuild(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="client tests ")
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name)
        self.write("build.zig.zon", """\
.{
    .name = .client_consumer,
    .version = "0.0.0",
    .fingerprint = 0x5ebd07e2799b2018,
    .dependencies = .{ .bazig = .{ .path = "../.." } },
    .paths = .{""},
}
""")
        self.write("build.zig", BUILD)
        self.write("src/main.zig", MAIN)
        self.write("web/package.json", '{ "type": "module" }\n')
        self.api()

    def write(self, name, text):
        path = self.app / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8", newline="\n")

    def api(self, extra="", contracts=""):
        self.write("src/api.zig", API.replace("EXTRA", extra).replace("CONTRACTS", contracts))

    def build(self, *args, ok=True):
        result = subprocess.run(["zig", "build", "--color", "off", "--cache-dir", ".zig-cache", *args], cwd=self.app,
                                capture_output=True, text=True, errors="replace", timeout=600)
        log = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, log)
        return log

    def cli(self, *args, ok=True):
        if not CLI.is_file():
            self.skipTest(f"build the CLI first with `zig build`: {CLI}")
        result = subprocess.run([str(CLI), *args], cwd=self.app, capture_output=True, text=True, errors="replace", timeout=600)
        log = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, log)
        return log

    def tsc(self, *files):
        if not TSC.is_file():
            self.skipTest(f"TypeScript not installed at {TSC}")
        return subprocess.run(["node", str(TSC), *STRICT, *files], cwd=self.app / "web",
                              capture_output=True, text=True, errors="replace", timeout=300)

    def test_generate_check_and_detect_stale_output(self):
        self.assertIn("is missing; run `bazig client:generate`", self.build("client-check", ok=False))
        self.build("client")
        client = self.app / "web/api.ts"
        first = client.read_bytes()
        self.assertIn(b"export function createClient", first)
        self.assertIn("is up to date", self.build("client-check"))
        client.write_bytes(first.replace(b"\n", b"\r\n"))
        self.assertIn("is up to date", self.build("client-check"))

        self.api(extra="pub const list = bazig.Contract(.{ .id = \"listPosts\", .method = .GET, .path = \"/posts\", "
                       ".responses = union(enum) { ok: []const Post } });", contracts=", list")
        self.assertIn("is stale; run `bazig client:generate`", self.build("client-check", ok=False))
        self.build("client")
        self.assertIn(b"listPosts:", client.read_bytes())

        generated = client.read_bytes()
        shutil.rmtree(self.app / ".zig-cache")
        self.build("client", "-Dclient-output=web/other.ts")
        self.assertEqual(generated, (self.app / "web/other.ts").read_bytes())

        self.cli("client:generate", "--output=web/cli.ts")
        self.assertEqual(generated, (self.app / "web/cli.ts").read_bytes())
        self.assertIn("is up to date", self.cli("client:check", "--output=web/cli.ts"))
        self.cli("client:check", "--against=web/cli.ts", ok=False)

    def test_client_type_checks_and_rejects_wrong_calls(self):
        self.build("client")
        self.write("web/use.ts", USE)
        self.write("web/run.ts", RUN)
        result = self.tsc("api.ts", "use.ts", "run.ts")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for bad in WRONG:
            with self.subTest(bad=bad):
                self.write("web/use.ts", USE + bad + "\n")
                result = self.tsc("use.ts")
                self.assertNotEqual(result.returncode, 0, bad)
                self.assertIn("use.ts", result.stdout)

    def test_client_runs_against_real_routes(self):
        self.build("client")
        self.build("install")
        self.write("web/run.ts", RUN)
        exe = self.app / "zig-out/bin" / ("server.exe" if os.name == "nt" else "server")
        env = dict(os.environ, APP_HOST="127.0.0.1", APP_PORT="0", APP_ENV="production")
        with subprocess.Popen([str(exe)], cwd=self.app, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as server:
            try:
                base = server.stdout.readline().strip()
                self.assertTrue(base.startswith("http://127.0.0.1:"), base)
                result = subprocess.run(["node", "run.ts", base, str(free_port())], cwd=self.app / "web",
                                        capture_output=True, text=True, errors="replace", timeout=120)
            finally:
                server.stdin.close()
                server.wait(timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        out = json.loads(result.stdout)
        self.assertEqual(out["success"], [200, {"id": 1, "title": "Hello", "viewer": "Bearer abc", "verbose": True}])
        self.assertEqual(out["notFound"], [404, "No such post"])
        self.assertEqual(out["invalid"], [422, "title", "min"])
        self.assertEqual(out["created"], {"id": 2, "title": "Zig", "viewer": None, "verbose": True})
        self.assertEqual(out["tag"], "a b/c?")
        self.assertEqual(out["signIn"], 303)
        self.assertEqual(out["noCsrf"], 403)
        self.assertEqual(out["photo"], {"caption": "Sea", "filename": "sea.png", "size": 5})
        self.assertEqual(out["csv"], "id,title\n1,Hello\n")
        self.assertEqual(out["legacy"][0], 200)
        self.assertIn("Expected JSON", out["legacy"][1])
        self.assertEqual(out["teapot"], 418)
        self.assertEqual(out["transport"], "transport")
        self.assertEqual(out["preAborted"], "cancelled")
        self.assertEqual(out["aborted"], "cancelled")
        self.assertEqual(out["thrown"], ["HTTP 404", "error"])

    def test_openapi_diff_accepts_compatible_and_rejects_breaking_changes(self):
        self.assertIn("is missing; nothing to compare against", self.build("openapi-diff", ok=False))
        self.build("openapi")
        self.api(extra="pub const list = bazig.Contract(.{ .id = \"listPosts\", .method = .GET, .path = \"/posts\", "
                       ".responses = union(enum) { ok: []const Post } });", contracts=", list")
        self.assertIn("No breaking changes against openapi.json", self.build("openapi-diff"))
        shutil.copy(self.app / "openapi.json", self.app / "released.json")
        self.assertIn("No breaking changes against released.json", self.cli("openapi:diff", "--against=released.json"))

        breaking = API.replace(".query = struct { verbose: bool = false },", ".query = struct { verbose: bool },")
        breaking = breaking.replace("pub const Tag = struct { name: []const u8 };", "pub const Tag = struct { label: []const u8 };")
        self.write("src/api.zig", breaking.replace("EXTRA", "").replace("CONTRACTS", ""))
        log = self.build("openapi-diff", ok=False)
        self.assertIn("GET /posts/{id}: query parameter `verbose` is now required", log)
        self.assertIn("GET /tags/{name}: removed 200 response field `name`", log)
        self.assertIn("2 breaking changes against openapi.json", log)

    def test_names_the_client_cannot_use_fail_to_compile(self):
        cases = {
            "the type `Upload` collides with the client name `Upload`": (
                "const Upload = struct { id: u32 };\npub const up = bazig.Contract(.{ .id = \"up\", .method = .GET, "
                ".path = \"/up\", .responses = union(enum) { ok: Upload } });", ", up"),
            "operation `showPost` collides with the client name `ShowPostInput`": (
                "pub const twin = bazig.Contract(.{ .id = \"ShowPost\", .method = .GET, .path = \"/twin\", "
                ".responses = union(enum) { ok: Tag } });", ", twin"),
        }
        for message, (extra, contracts) in cases.items():
            with self.subTest(message=message):
                self.api(extra=extra, contracts=contracts)
                self.assertIn(message, self.build("client", ok=False))


if __name__ == "__main__":
    unittest.main()
