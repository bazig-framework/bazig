const std = @import("std");
const Context = @import("bazig").Context;

/// When full, a new key replaces an expired bucket, else the one with the fewest attempts (the
/// oldest among equals), so a flood of distinct keys never locks out new users and rarely frees a
/// key that is already being limited.
pub fn RateLimiter(comptime capacity: usize) type {
    if (capacity == 0) @compileError("RateLimiter needs a nonzero capacity");
    return struct {
        const Entry = struct { key: u64 = 0, until: i64 = 0, count: u32 = 0 };
        entries: [capacity]Entry = @splat(.{}),
        limit: u32 = 5,
        seconds: u32 = 60,
        mutex: std.Io.Mutex = .init,
        secret: ?[Sip.key_length]u8 = null,
        const Sip = std.crypto.auth.siphash.SipHash64(1, 3);
        pub fn retry(self: *@This(), io: std.Io, key: []const u8, now: i64) u32 {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.secret == null) {
                var secret: [Sip.key_length]u8 = undefined;
                io.random(&secret);
                self.secret = secret;
            }
            const hash = Sip.toInt(key, &self.secret.?);
            var victim = &self.entries[0];
            for (&self.entries) |*entry| {
                if (entry.key == hash and entry.until > now) {
                    if (entry.count >= self.limit) return @intCast(entry.until - now);
                    entry.count += 1;
                    return 0;
                }
                if (evictsBefore(entry, victim, now)) victim = entry;
            }
            victim.* = .{ .key = hash, .until = now + self.seconds, .count = 1 };
            return 0;
        }
        fn evictsBefore(a: *const Entry, b: *const Entry, now: i64) bool {
            const a_live = a.until > now;
            if (a_live != (b.until > now)) return !a_live;
            if (a.count != b.count) return a.count < b.count;
            return a.until < b.until;
        }
        pub fn allow(self: *@This(), ctx: *Context, key: []const u8) !bool {
            const delay = self.retry(ctx.io, key, std.Io.Clock.awake.now(ctx.io).toSeconds());
            if (delay == 0) return true;
            ctx.status = .too_many_requests;
            ctx.response.retry_after = try std.fmt.allocPrint(ctx.allocator(), "{d}", .{delay});
            try ctx.text("Too many requests");
            return false;
        }
    };
}
