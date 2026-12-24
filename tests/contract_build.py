from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

BUILD = """\
const std = @import("std");

pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{ .name = "app", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "bazig", .module = b.dependency("bazig", .{}).module("bazig") }},
    }) });
    b.getInstallStep().dependOn(&exe.step);
}
"""

MAIN = """\
const std = @import("std");
const bazig = @import("bazig");

const Item = struct { name: []const u8 };

const op = bazig.Contract(.{
    .id = ID,
    .method = METHOD,
    .path = PATH,
    .params = PARAMS,
    .query = QUERY,
    .body = BODY,
    .responses = RESPONSES,
});

fn handle(_: *bazig.Context, _: op.Input) !op.Response {
    return RETURN;
}

pub fn main() !void {
    var app = try bazig.Application.init(std.heap.page_allocator, .{});
    try app.REGISTER;
}
"""

VALID = {
    "ID": '"showItem"', "METHOD": ".POST", "PATH": '"/items/:id"', "PARAMS": "struct { id: u32 }",
    "QUERY": "struct {}", "BODY": ".{ .json = Item }", "RESPONSES": "union(enum) { ok: Item, not_found }",
    "RETURN": '.{ .ok = .{ .name = "x" } }', "REGISTER": "operation(op, handle)",
}


class ContractBuild(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".zig-cache"
        cache.mkdir(exist_ok=True)
        temp = tempfile.TemporaryDirectory(dir=cache, prefix="contract tests ")
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name)
        (self.app / "build.zig.zon").write_text("""\
.{
    .name = .contract_consumer,
    .version = "0.0.0",
    .fingerprint = 0xe5ec2cd86e7fc20a,
    .dependencies = .{ .bazig = .{ .path = "../.." } },
    .paths = .{""},
}
""", encoding="utf-8")
        (self.app / "build.zig").write_text(BUILD, encoding="utf-8")

    def build(self, ok=True, **changes):
        source = MAIN
        for key, value in {**VALID, **changes}.items():
            source = source.replace(key, value)
        (self.app / "main.zig").write_text(source, encoding="utf-8")
        result = subprocess.run(["zig", "build", "--color", "off"], cwd=self.app,
                                capture_output=True, text=True, errors="replace", timeout=600)
        log = result.stdout + result.stderr
        self.assertEqual(result.returncode == 0, ok, log)
        return log

    def test_valid_contract_compiles(self):
        self.build()

    def test_invalid_declarations_and_responses_fail_with_reasons(self):
        cases = [
            ({"RETURN": '.{ .created = .{ .name = "x" } }'}, "no field named 'created'"),
            ({"RETURN": ".{ .ok = 5 }"}, "expected type"),
            ({"RESPONSES": "union(enum) { okay: Item }", "RETURN": '.{ .okay = .{ .name = "x" } }'}, "is not a std.http.Status name"),
            ({"RESPONSES": "union(enum) { @\"continue\": Item }", "RETURN": '.{ .@"continue" = .{ .name = "x" } }'}, "must have a 2xx-5xx status"),
            ({"RESPONSES": "Item", "RETURN": '.{ .name = "x" }'}, "responses must be a union(enum)"),
            ({"PATH": '"/items/:key"'}, "path capture `:key` has no field in params"),
            ({"PATH": '"/items"'}, "every params field must be a capture"),
            ({"PARAMS": "struct { id: ?u32 }"}, "path parameters cannot be optional"),
            ({"ID": '"show-item"'}, "invalid operation id"),
            ({"METHOD": ".GET"}, "GET operations cannot declare a body"),
            ({"QUERY": "struct { item: Item }"}, "unsupported query field type"),
            ({"BODY": ".{ .multipart = Item }"}, "register multipart contracts with app.uploadOperation"),
            ({"REGISTER": 'uploadOperation(op, .{ .max_bytes = 1, .temp_dir = "t" }, handle)'}, "uploadOperation needs a multipart body"),
            ({"BODY": ".{ .json = struct { name: []const u8, pub const schema = .{ .title = .{} }; } }"}, ".schema names unknown field `title`"),
            ({"BODY": ".{ .json = struct { name: []const u8, pub const schema = .{ .name = .{ .maxLength = 3 } }; } }"}, "has unknown annotation `maxLength`"),
        ]
        for changes, message in cases:
            with self.subTest(message=message):
                self.assertIn(message, self.build(ok=False, **changes))


if __name__ == "__main__":
    unittest.main()
