//! They are opaque, never secret, and safe to log or send as a header.
const std = @import("std");

pub const max_len = 64;

pub fn valid(id: []const u8) bool {
    if (id.len == 0 or id.len > max_len) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != ':' and c != '-') return false;
    return true;
}

threadlocal var seeded: bool = false;
threadlocal var prng: std.Random.DefaultPrng = undefined;

pub fn generate(io: std.Io, buf: *[24]u8) []const u8 {
    if (!seeded) {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        prng = .init(@bitCast(seed));
        seeded = true;
    }
    var raw: [12]u8 = undefined;
    const a = prng.next();
    const b = prng.next();
    @memcpy(raw[0..8], std.mem.asBytes(&a));
    @memcpy(raw[8..12], std.mem.asBytes(&b)[0..4]);
    buf.* = std.fmt.bytesToHex(raw, .lower);
    return buf;
}
