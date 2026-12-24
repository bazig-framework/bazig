const std = @import("std");
const t = std.testing;
const b = @import("bazig");
const Keyring = b.keys.Keyring;

const key_a = "YWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWE=";
const key_b = "YmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmI=";
const key_c = "Y2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2M=";

test "fromEnv reads BAZIG_APP_KEY and BAZIG_PREVIOUS_KEYS and rejects weak or malformed keys" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try t.expectError(error.MissingAppKey, Keyring.fromEnv(&env));
    try env.put("BAZIG_APP_KEY", "c2hvcnQ=");
    try t.expectError(error.InvalidAppKey, Keyring.fromEnv(&env));
    try env.put("BAZIG_APP_KEY", "not base64!");
    try t.expectError(error.InvalidAppKey, Keyring.fromEnv(&env));
    try env.put("BAZIG_APP_KEY", " " ++ key_a ++ "\n");
    try t.expectEqual(0, (try Keyring.fromEnv(&env)).previous_len);
    try env.put("BAZIG_PREVIOUS_KEYS", key_b ++ " , " ++ key_c ++ ",");
    try t.expectEqual(2, (try Keyring.fromEnv(&env)).previous_len);
    try env.put("BAZIG_PREVIOUS_KEYS", key_b ++ ",c2hvcnQ=");
    try t.expectError(error.InvalidPreviousKeys, Keyring.fromEnv(&env));
    try env.put("BAZIG_PREVIOUS_KEYS", key_b ++ "," ++ key_b ++ "," ++ key_b ++ "," ++ key_b ++ "," ++ key_b ++ "," ++ key_b ++ "," ++ key_b ++ "," ++ key_b ++ "," ++ key_b);
    try t.expectError(error.InvalidPreviousKeys, Keyring.fromEnv(&env));
}

test "values signed with a previous key verify during rotation and new ones use the current key" {
    const old = try Keyring.parse(key_a, "");
    const rotated = try Keyring.parse(key_b, key_a);
    const fresh = try Keyring.parse(key_b, "");

    const legacy = try old.sign(t.allocator, "theme", "dark");
    defer t.allocator.free(legacy);
    try t.expectEqualStrings("dark", rotated.unsign("theme", legacy).?);
    try t.expectEqual(null, fresh.unsign("theme", legacy));

    const current = try rotated.sign(t.allocator, "theme", "dark");
    defer t.allocator.free(current);
    try t.expectEqualStrings("dark", fresh.unsign("theme", current).?);
    try t.expectEqual(null, old.unsign("theme", current));
}

test "signatures bind purpose and value and reject malformed input" {
    const keys = try Keyring.parse(key_a, "");
    const signed = try keys.sign(t.allocator, "theme", "dark.mode");
    defer t.allocator.free(signed);
    try t.expectEqualStrings("dark.mode", keys.unsign("theme", signed).?);
    try t.expectEqual(null, keys.unsign("locale", signed));
    var tampered = try t.allocator.dupe(u8, signed);
    defer t.allocator.free(tampered);
    tampered[0] = 'D';
    try t.expectEqual(null, keys.unsign("theme", tampered));
    tampered[0] = 'd';
    tampered[tampered.len - 1] ^= 1;
    try t.expectEqual(null, keys.unsign("theme", tampered));
    try t.expectEqual(null, keys.unsign("theme", "dark"));
    try t.expectEqual(null, keys.unsign("theme", ""));
    try t.expectEqual(null, keys.unsign("theme", signed[0 .. signed.len - 1]));
}

fn split(url: []const u8) struct { []const u8, []const u8 } {
    const q = std.mem.findScalar(u8, url, '?') orelse return .{ url, "" };
    return .{ url[0..q], url[q + 1 ..] };
}

test "signed URLs expire, reject tampering and verify with a previous key" {
    const old = try Keyring.parse(key_a, "");
    const rotated = try Keyring.parse(key_b, key_a);
    const url = try old.signUrl(t.allocator, "/downloads/7?size=2", 1000);
    defer t.allocator.free(url);
    try t.expect(std.mem.startsWith(u8, url, "/downloads/7?size=2&expires=1000&signature="));
    const path, const query = split(url);
    try t.expect(old.verifyUrl(path, query, 999));
    try t.expect(rotated.verifyUrl(path, query, 999));
    try t.expect(!rotated.verifyUrl(path, query, 1000));
    try t.expect(!(try Keyring.parse(key_b, "")).verifyUrl(path, query, 999));
    try t.expect(!old.verifyUrl("/downloads/8", query, 999));
    const forged = try std.mem.replaceOwned(u8, t.allocator, query, "size=2", "size=3");
    defer t.allocator.free(forged);
    try t.expect(!old.verifyUrl(path, forged, 999));
    const extended = try std.mem.replaceOwned(u8, t.allocator, query, "expires=1000", "expires=9000");
    defer t.allocator.free(extended);
    try t.expect(!old.verifyUrl(path, extended, 999));
    try t.expect(!old.verifyUrl(path, "size=2", 999));
    try t.expect(!old.verifyUrl(path, "", 999));

    const bare = try rotated.signUrl(t.allocator, "/unsubscribe", 50);
    defer t.allocator.free(bare);
    try t.expect(std.mem.startsWith(u8, bare, "/unsubscribe?expires=50&signature="));
    const bare_path, const bare_query = split(bare);
    try t.expect((try Keyring.parse(key_c, key_b)).verifyUrl(bare_path, bare_query, 49));
    try t.expect(!old.verifyUrl(bare_path, bare_query, 49));

    try t.expectError(error.InvalidUrl, old.signUrl(t.allocator, "https://example.test/x", 1));
    try t.expectError(error.InvalidUrl, old.signUrl(t.allocator, "/x#top", 1));
}

fn signBoth(gpa: std.mem.Allocator) !void {
    const keys = try Keyring.parse(key_a, key_b);
    const value = try keys.sign(gpa, "p", "v");
    defer gpa.free(value);
    const url = try keys.signUrl(gpa, "/a?b=c", 1);
    defer gpa.free(url);
}

test "signing frees everything on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, signBoth, .{});
}

var test_keys: Keyring = undefined;

fn setTheme(ctx: *b.Context) !void {
    try ctx.setSignedCookie(&test_keys, "theme", "dark", "; Path=/; HttpOnly; SameSite=Lax");
    try ctx.text("set");
}

fn readTheme(ctx: *b.Context) !void {
    try ctx.text(ctx.signedCookie(&test_keys, "theme") orelse "none");
}

fn download(ctx: *b.Context) !void {
    if (!test_keys.verifyUrl(ctx.route.path, ctx.query, 1000)) {
        ctx.status = .forbidden;
        return ctx.text("expired or invalid");
    }
    try ctx.text("file");
}

test "signed cookies and URLs round-trip through requests and survive a key rotation" {
    test_keys = try Keyring.parse(key_a, "");
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/set", setTheme);
    try app.get("/get", readTheme);
    try app.get("/files/:id", download);
    app.finalize();

    var browser = b.testing.Browser.init(&app, t.allocator, t.io);
    defer browser.deinit();
    var set = try browser.get("/set");
    defer set.deinit();
    try t.expect(std.mem.startsWith(u8, set.header("set-cookie").?, "theme=dark."));
    try t.expect(std.mem.endsWith(u8, set.header("set-cookie").?, "; Path=/; HttpOnly; SameSite=Lax"));

    test_keys = try Keyring.parse(key_b, key_a);
    var read = try browser.get("/get");
    defer read.deinit();
    try t.expectEqualStrings("dark", read.body);

    test_keys = try Keyring.parse(key_b, "");
    var dropped = try browser.get("/get");
    defer dropped.deinit();
    try t.expectEqualStrings("none", dropped.body);

    var client = b.testing.Client.init(&app, t.allocator, t.io);
    var forged = try client.request(.GET, "/get", "", &.{.{ .name = "Cookie", .value = "theme=light.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }});
    defer forged.deinit();
    try t.expectEqualStrings("none", forged.body);

    const url = try (try Keyring.parse(key_a, "")).signUrl(t.allocator, "/files/7?size=2", 2000);
    defer t.allocator.free(url);
    test_keys = try Keyring.parse(key_b, key_a);
    var ok = try client.get(url);
    defer ok.deinit();
    try t.expectEqual(.ok, ok.status);
    test_keys = try Keyring.parse(key_b, "");
    var denied = try client.get(url);
    defer denied.deinit();
    try t.expectEqual(.forbidden, denied.status);
}

test "setSignedCookie rejects names and values that would break the cookie header" {
    test_keys = try Keyring.parse(key_a, "");
    var app = try b.Application.init(t.allocator, .{});
    defer app.deinit();
    try app.get("/bad", badCookie);
    app.finalize();
    var client = b.testing.Client.init(&app, t.allocator, t.io);
    var res = try client.get("/bad");
    defer res.deinit();
    try t.expectEqualStrings("ok", res.body);
}

fn badCookie(ctx: *b.Context) !void {
    try t.expectError(error.InvalidCookie, ctx.setSignedCookie(&test_keys, "a=b", "v", ""));
    try t.expectError(error.InvalidCookie, ctx.setSignedCookie(&test_keys, "", "v", ""));
    try t.expectError(error.InvalidCookie, ctx.setSignedCookie(&test_keys, "theme", "a;b", ""));
    try t.expectError(error.InvalidCookie, ctx.setSignedCookie(&test_keys, "theme", "a b", ""));
    try ctx.text("ok");
}
