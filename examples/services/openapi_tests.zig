const std = @import("std");
const openapi = @import("bazig_openapi");
const api = @import("contracts").openapi;

const info: openapi.Info = info: {
    var out: openapi.Info = .{ .title = "", .version = "" };
    for (@typeInfo(@TypeOf(api.info)).@"struct".field_names) |name| @field(out, name) = @field(api.info, name);
    break :info out;
};

fn sameIgnoringCr(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and a[i] == '\r') i += 1;
        while (j < b.len and b[j] == '\r') j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        if (a[i] != b[j]) return false;
        i += 1;
        j += 1;
    }
}

test "services OpenAPI and client snapshots match the committed files" {
    const t = std.testing;
    var doc: std.Io.Writer.Allocating = .init(t.allocator);
    defer doc.deinit();
    try openapi.write(t.allocator, &doc.writer, info, api.contracts);
    try t.expect(sameIgnoringCr(doc.written(), @embedFile("openapi.json")));

    var client: std.Io.Writer.Allocating = .init(t.allocator);
    defer client.deinit();
    try openapi.writeClient(&client.writer, api.contracts);
    try t.expect(sameIgnoringCr(client.written(), @embedFile("client.ts")));
}
