const std = @import("std");
const t = std.testing;
const assets = @import("bazig_assets");

fn expectFile(root: std.Io.Dir, name: []const u8, expected: []const u8) !void {
    const content = try assets.read(t.allocator, t.io, root, name, expected.len);
    defer t.allocator.free(content);
    try t.expectEqualStrings(expected, content);
}

test "read nested regular files with inclusive bounds and confined names" {
    var src = t.tmpDir(.{});
    defer src.cleanup();
    try src.dir.createDirPath(t.io, "a/b");
    try src.dir.writeFile(t.io, .{ .sub_path = "a/b/app.js", .data = "code" });
    try src.dir.writeFile(t.io, .{ .sub_path = "blank", .data = "" });
    try expectFile(src.dir, "a/b/app.js", "code");
    try expectFile(src.dir, "blank", "");
    try t.expectError(error.AssetTooLarge, assets.read(t.allocator, t.io, src.dir, "a/b/app.js", 3));
    try t.expectError(error.FileNotFound, assets.read(t.allocator, t.io, src.dir, "a/b/missing", 16));
    try t.expectError(error.NotRegularFile, assets.read(t.allocator, t.io, src.dir, "a/b", 16));
    for ([_][]const u8{ "../file", "/file", "a/../file", "a/b\\app.js" }) |name| {
        try t.expectError(error.InvalidPath, assets.read(t.allocator, t.io, src.dir, name, 16));
    }
}

test "install named files, publish manifest last and preserve older URLs across edits" {
    var src = t.tmpDir(.{});
    defer src.cleanup();
    var dst = t.tmpDir(.{});
    defer dst.cleanup();
    try src.dir.createDirPath(t.io, "js");
    try src.dir.writeFile(t.io, .{ .sub_path = "js/app.js", .data = "one" });
    try src.dir.writeFile(t.io, .{ .sub_path = "app.css", .data = "css" });
    const names = &[_][]const u8{ "js/app.js", "app.css" };
    var initial = try assets.build(t.allocator, t.io, src.dir, dst.dir, names, 6);
    defer initial.deinit();
    const old = try initial.path("js/app.js");
    try t.expect(!std.mem.eql(u8, old, "js/app.js"));
    try expectFile(dst.dir, old, "one");
    var json: std.Io.Writer.Allocating = .init(t.allocator);
    defer json.deinit();
    try initial.write(&json.writer);
    try expectFile(dst.dir, "manifest.json", json.written());
    try src.dir.writeFile(t.io, .{ .sub_path = "js/app.js", .data = "two" });
    try t.expectError(error.AssetTooLarge, assets.build(t.allocator, t.io, src.dir, dst.dir, names, 5));
    try t.expectError(error.FileNotFound, assets.build(t.allocator, t.io, src.dir, dst.dir, &.{ "app.css", "missing" }, 6));
    try expectFile(dst.dir, "manifest.json", json.written());
    var edited = try assets.build(t.allocator, t.io, src.dir, dst.dir, names, 6);
    defer edited.deinit();
    const new = try edited.path("js/app.js");
    try t.expect(!std.mem.eql(u8, old, new));
    try t.expectEqualStrings(try initial.path("app.css"), try edited.path("app.css"));
    try expectFile(dst.dir, old, "one");
    try expectFile(dst.dir, new, "two");
    json.clearRetainingCapacity();
    try edited.write(&json.writer);
    try expectFile(dst.dir, "manifest.json", json.written());
}

fn exercise(gpa: std.mem.Allocator, source: std.Io.Dir, dest: std.Io.Dir) !void {
    var built = try assets.build(gpa, t.io, source, dest, &.{ "a", "b" }, 2);
    defer built.deinit();
    try expectFile(dest, try built.path("a"), "A");
}

test "release all temporary file buffers on allocation failures" {
    var src = t.tmpDir(.{});
    defer src.cleanup();
    var dst = t.tmpDir(.{});
    defer dst.cleanup();
    try src.dir.writeFile(t.io, .{ .sub_path = "a", .data = "A" });
    try src.dir.writeFile(t.io, .{ .sub_path = "b", .data = "B" });
    try t.checkAllAllocationFailures(t.allocator, exercise, .{ src.dir, dst.dir });
}
