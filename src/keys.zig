//! `BAZIG_APP_KEY` signs; each key in the comma-separated `BAZIG_PREVIOUS_KEYS` still verifies, so
//! values, cookies and URLs signed before a rotation stay valid until the old key is removed.
//!
//! Signatures are HMAC-SHA256 over a purpose and the value, compared in constant time and encoded
//! as 43 URL-safe Base64 characters.
const std = @import("std");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const b64 = std.base64.url_safe_no_pad.Encoder;

pub const signature_len = 43;
pub const max_previous = 8;

const Key = struct {
    bytes: [64]u8 = undefined,
    len: u8 = 0,

    fn parse(text: []const u8) ?Key {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const decoder = std.base64.standard.Decoder;
        const n = decoder.calcSizeForSlice(trimmed) catch return null;
        if (n < 32 or n > 64) return null;
        var key: Key = .{ .len = @intCast(n) };
        decoder.decode(key.bytes[0..n], trimmed) catch return null;
        return key;
    }

    fn mac(key: *const Key, parts: []const []const u8) [signature_len]u8 {
        var h = HmacSha256.init(key.bytes[0..key.len]);
        for (parts) |part| {
            h.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, part.len)));
            h.update(part);
        }
        var raw: [HmacSha256.mac_length]u8 = undefined;
        h.final(&raw);
        var out: [signature_len]u8 = undefined;
        _ = b64.encode(&out, &raw);
        return out;
    }
};

/// A plain value with no allocations; copy it freely and share it across threads.
pub const Keyring = struct {
    current: Key,
    previous: [max_previous]Key = @splat(.{}),
    previous_len: u8 = 0,

    /// No environment slices are retained.
    pub fn fromEnv(env: *const std.process.Environ.Map) !Keyring {
        return parse(env.get("BAZIG_APP_KEY") orelse return error.MissingAppKey, env.get("BAZIG_PREVIOUS_KEYS") orelse "");
    }

    pub fn parse(current: []const u8, previous: []const u8) !Keyring {
        var ring: Keyring = .{ .current = Key.parse(current) orelse return error.InvalidAppKey };
        var items = std.mem.splitScalar(u8, previous, ',');
        while (items.next()) |item| {
            if (std.mem.trim(u8, item, " \t\r\n").len == 0) continue;
            if (ring.previous_len == max_previous) return error.InvalidPreviousKeys;
            ring.previous[ring.previous_len] = Key.parse(item) orelse return error.InvalidPreviousKeys;
            ring.previous_len += 1;
        }
        return ring;
    }

    fn verify(ring: *const Keyring, parts: []const []const u8, signature: []const u8) bool {
        if (signature.len != signature_len) return false;
        const given = signature[0..signature_len].*;
        if (std.crypto.timing_safe.eql([signature_len]u8, ring.current.mac(parts), given)) return true;
        for (ring.previous[0..ring.previous_len]) |*key| {
            if (std.crypto.timing_safe.eql([signature_len]u8, key.mac(parts), given)) return true;
        }
        return false;
    }

    /// The caller owns the result.
    pub fn sign(ring: *const Keyring, gpa: std.mem.Allocator, purpose: []const u8, value: []const u8) ![]u8 {
        return std.fmt.allocPrint(gpa, "{s}.{s}", .{ value, &ring.current.mac(&.{ "value", purpose, value }) });
    }

    /// Borrows `signed`.
    pub fn unsign(ring: *const Keyring, purpose: []const u8, signed: []const u8) ?[]const u8 {
        if (signed.len <= signature_len or signed[signed.len - signature_len - 1] != '.') return null;
        const value = signed[0 .. signed.len - signature_len - 1];
        return if (ring.verify(&.{ "value", purpose, value }, signed[signed.len - signature_len ..])) value else null;
    }

    /// The caller owns the result.
    pub fn signUrl(ring: *const Keyring, gpa: std.mem.Allocator, target: []const u8, expires: i64) ![]u8 {
        if (!std.mem.startsWith(u8, target, "/") or std.mem.findScalar(u8, target, '#') != null) return error.InvalidUrl;
        const q = std.mem.findScalar(u8, target, '?');
        const path = target[0 .. q orelse target.len];
        const query = if (q) |i| target[i + 1 ..] else "";
        const head = try std.fmt.allocPrint(gpa, "{s}{s}expires={d}", .{ query, if (query.len == 0) "" else "&", expires });
        defer gpa.free(head);
        return std.fmt.allocPrint(gpa, "{s}?{s}&signature={s}", .{ path, head, &ring.current.mac(&.{ "url", path, head }) });
    }

    pub fn verifyUrl(ring: *const Keyring, path: []const u8, query: []const u8, now: i64) bool {
        const marker = "&signature=";
        if (query.len < marker.len + signature_len) return false;
        const head = query[0 .. query.len - marker.len - signature_len];
        if (!std.mem.eql(u8, query[head.len..][0..marker.len], marker)) return false;
        const field = head[if (std.mem.findScalarLast(u8, head, '&')) |i| i + 1 else 0..];
        if (!std.mem.startsWith(u8, field, "expires=")) return false;
        const digits = field["expires=".len..];
        if (digits.len == 0 or digits.len > 18) return false;
        for (digits) |c| if (!std.ascii.isDigit(c)) return false;
        const expires = std.fmt.parseInt(i64, digits, 10) catch return false;
        return ring.verify(&.{ "url", path, head }, query[query.len - signature_len ..]) and now < expires;
    }
};
