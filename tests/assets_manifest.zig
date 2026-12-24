const std = @import("std");
const assets = @import("bazig_assets");
const Manifest = assets.Manifest;
const Input = assets.Input;
const t = std.testing;
const Writer = std.Io.Writer;

const abc = "ba7816bf8f01cfea414140de5dae2223";
const css = "css/app." ++ abc ++ ".css";
const fixture = "{\"css/app.css\":\"" ++ css ++ "\",\"robots.txt\":\"robots.txt\"}";

test "manifest bytes are stable across input order and follow content changes" {
    const a: Input = .{ .name = "css/app.css", .bytes = "abc" };
    const b: Input = .{ .name = "robots.txt", .bytes = "ok", .fingerprint = false };
    for ([_][2]Input{ .{ a, b }, .{ b, a } }) |inputs| {
        var m = try Manifest.init(t.allocator, &inputs);
        defer m.deinit();
        try t.expectEqualStrings(css, try m.path(a.name));
        try t.expectEqualStrings(b.name, try m.path(b.name));
        try t.expectError(error.MissingAsset, m.path("unknown.css"));
        var buf: [256]u8 = undefined;
        var out = Writer.fixed(&buf);
        try m.write(&out);
        try t.expectEqualStrings(fixture, out.buffered());
        out = .fixed(buf[0..3]);
        try t.expectError(error.WriteFailed, m.write(&out));
    }
    var changed = try Manifest.init(t.allocator, &.{.{ .name = a.name, .bytes = "abcd" }});
    defer changed.deinit();
    try t.expect(!std.mem.eql(u8, css, try changed.path(a.name)));
    try t.expect(Manifest.matches(a.name, css, "abc"));
    try t.expect(!Manifest.matches(a.name, css, "changed"));
    try t.expect(!Manifest.matches("other.css", css, "abc"));
    try t.expect(Manifest.matches(b.name, b.name, "changed"));
}

fn lifetime(gpa: std.mem.Allocator) !void {
    var name = "archive.v1.tar.gz".*;
    var bytes = "abc".*;
    var m = try Manifest.init(gpa, &.{
        .{ .name = &name, .bytes = &bytes },
        .{ .name = "LICENSE", .bytes = &bytes },
    });
    defer m.deinit();
    @memset(&name, 'x');
    @memset(&bytes, 'x');
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    try m.write(&out);
    var parsed = try Manifest.parse(gpa, out.buffered());
    defer parsed.deinit();
    @memset(&buf, 0);
    try t.expectEqualStrings("archive.v1.tar." ++ abc ++ ".gz", try parsed.path("archive.v1.tar.gz"));
    try t.expectEqualStrings("LICENSE." ++ abc, try parsed.path("LICENSE"));
}

test "manifest creation and parsing own all strings and clean up on failure" {
    try t.checkAllAllocationFailures(t.allocator, lifetime, .{});
}

test "duplicates, path collisions and malformed manifests are rejected" {
    const a: Input = .{ .name = "css/app.css", .bytes = "abc" };
    try t.expectError(error.DuplicateName, Manifest.init(t.allocator, &.{ a, a }));
    try t.expectError(error.DuplicatePath, Manifest.init(t.allocator, &.{ a, .{ .name = css, .bytes = "other", .fingerprint = false } }));
    try t.expectError(error.InvalidPath, Manifest.init(t.allocator, &.{.{ .name = "../a", .bytes = "" }}));
    try t.expectError(error.DuplicateName, Manifest.parse(t.allocator, "{\"a\":\"a\",\"\\u0061\":\"a\"}"));
    for ([_][]const u8{
        "",              "[]",                "{}{}",                           "{\"x\":4}",           "{\"x\":{}}",                                     "{\"x\":\"x\"",
        "{\"x\":\"y\"}", "{\"x\":\"x.123\"}", "{\"x\":\"x." ++ abc ++ ".js\"}", "{\"../x\":\"../x\"}", "{\"x\":\"x.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaag\"}",
    }) |bad| try t.expectError(error.InvalidManifest, Manifest.parse(t.allocator, bad));
}
