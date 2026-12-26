const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Civil = struct { year: i64, month: u8, day: u8 };

pub fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, month) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}

pub fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = yoe + era * 400 + @intFromBool(month <= 2), .month = @intCast(month), .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1) };
}

pub fn weekday(days: i64) u8 {
    return @intCast(@mod(days + 4, 7));
}

pub fn daysInMonth(year: i64, month: u8) u8 {
    const lengths = [12]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    return if (month == 2 and leap) 29 else lengths[month - 1];
}

pub fn writeIso(w: *std.Io.Writer, ms: i64) std.Io.Writer.Error!void {
    const s = @divFloor(ms, 1000);
    const date = civilFromDays(@divFloor(s, 86400));
    const sod: u64 = @intCast(@mod(s, 86400));
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ @as(u64, @intCast(date.year)), date.month, date.day, sod / 3600, sod / 60 % 60, sod % 60 });
}

/// The POSIX TZ string that TZif footers use for times after the last transition.
pub const Rule = struct {
    std_offset: i32,
    dst: ?Daylight = null,

    pub const When = struct { month: u8, week: u8, day: u8, time: i32 = 7200 };
    pub const Daylight = struct { offset: i32, start: When, end: When };

    pub fn parse(s: Bytes) !Rule {
        var p = Parser{ .s = s };
        try p.name();
        const std_offset = -try p.hms(24);
        if (p.i == s.len) return .{ .std_offset = std_offset };
        try p.name();
        const offset = if (p.i < s.len and s[p.i] != ',') -try p.hms(24) else std_offset + 3600;
        try p.expect(',');
        const start = try p.when();
        try p.expect(',');
        const end = try p.when();
        if (p.i != s.len) return error.InvalidRule;
        return .{ .std_offset = std_offset, .dst = .{ .offset = offset, .start = start, .end = end } };
    }

    pub fn offsetAt(r: Rule, t: i64) i32 {
        const d = r.dst orelse return r.std_offset;
        const year = civilFromDays(@divFloor(t + r.std_offset, 86400)).year;
        const start = at(d.start, year) - r.std_offset;
        const end = at(d.end, year) - d.offset;
        const daylight = if (start < end) t >= start and t < end else !(t >= end and t < start);
        return if (daylight) d.offset else r.std_offset;
    }

    fn at(w: When, year: i64) i64 {
        const first = daysFromCivil(year, w.month, 1);
        var day = 1 + @mod(@as(i64, w.day) - weekday(first), 7) + (@as(i64, w.week) - 1) * 7;
        while (day > daysInMonth(year, w.month)) day -= 7;
        return (first + day - 1) * 86400 + w.time;
    }

    const Parser = struct {
        s: Bytes,
        i: usize = 0,

        fn expect(p: *Parser, ch: u8) !void {
            if (p.i >= p.s.len or p.s[p.i] != ch) return error.InvalidRule;
            p.i += 1;
        }
        fn name(p: *Parser) !void {
            const start = p.i;
            if (p.i < p.s.len and p.s[p.i] == '<') {
                const end = std.mem.findScalarPos(u8, p.s, p.i, '>') orelse return error.InvalidRule;
                p.i = end + 1;
                if (end - start < 4) return error.InvalidRule;
                return;
            }
            while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
            if (p.i - start < 3) return error.InvalidRule;
        }
        fn number(p: *Parser, max: i32) !i32 {
            const start = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i]) and p.i - start < 3) p.i += 1;
            const n = std.fmt.parseInt(i32, p.s[start..p.i], 10) catch return error.InvalidRule;
            if (n > max) return error.InvalidRule;
            return n;
        }
        fn hms(p: *Parser, max_hours: i32) !i32 {
            var sign: i32 = 1;
            if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) {
                if (p.s[p.i] == '-') sign = -1;
                p.i += 1;
            }
            var total = 3600 * try p.number(max_hours);
            for ([_]i32{ 60, 1 }) |unit| {
                if (p.i >= p.s.len or p.s[p.i] != ':') break;
                p.i += 1;
                total += unit * try p.number(59);
            }
            return sign * total;
        }
        fn when(p: *Parser) !When {
            if (p.i >= p.s.len or p.s[p.i] != 'M') return error.UnsupportedRule;
            p.i += 1;
            var w: When = .{ .month = @intCast(try p.number(12)), .week = 0, .day = 0 };
            try p.expect('.');
            w.week = @intCast(try p.number(5));
            try p.expect('.');
            w.day = @intCast(try p.number(6));
            if (w.month == 0 or w.week == 0) return error.InvalidRule;
            if (p.i < p.s.len and p.s[p.i] == '/') {
                p.i += 1;
                w.time = try p.hms(167);
            }
            return w;
        }
    };
};

pub const Shift = struct { at: i64, offset: i32 };

/// A zone owns `shifts` when parsed or loaded and borrows `name`.
pub const Zone = struct {
    name: Bytes = "UTC",
    initial: i32 = 0,
    shifts: []const Shift = &.{},
    rule: ?Rule = null,

    pub const utc: Zone = .{};

    /// Build a static timezone from a POSIX TZ rule string (for example `"EST5EDT,M3.2.0,M11.1.0"`).
    /// No allocations are made; `name` is borrowed.
    pub fn fromRule(name: Bytes, posix_tz: Bytes) !Zone {
        return .{ .name = name, .rule = try Rule.parse(posix_tz) };
    }

    pub fn parse(gpa: Allocator, name: Bytes, tzif: Bytes) !Zone {
        var reader: std.Io.Reader = .fixed(tzif);
        var tz = std.Tz.parse(gpa, &reader) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidZone;
        defer tz.deinit();
        if (tz.timetypes.len == 0) return error.InvalidZone;
        const rule = if (tz.footer) |footer| Rule.parse(footer) catch return error.UnsupportedZone else null;
        const shifts = try gpa.alloc(Shift, tz.transitions.len);
        for (shifts, tz.transitions) |*s, tr| s.* = .{ .at = tr.ts, .offset = tr.timetype.offset };
        return .{ .name = name, .initial = tz.timetypes[0].offset, .shifts = shifts, .rule = rule };
    }

    pub fn load(gpa: Allocator, io: std.Io, dir: std.Io.Dir, name: Bytes) !Zone {
        if (!validName(name)) return error.InvalidZone;
        const bytes = dir.readFileAlloc(io, name, gpa, .limited(1 << 20)) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.UnknownZone;
        defer gpa.free(bytes);
        return parse(gpa, name, bytes);
    }

    pub fn deinit(z: *Zone, gpa: Allocator) void {
        gpa.free(z.shifts);
        z.* = undefined;
    }

    pub fn offsetAt(z: *const Zone, t: i64) i32 {
        const s = z.shifts;
        if (s.len == 0 or t >= s[s.len - 1].at) {
            if (z.rule) |r| return r.offsetAt(t);
            return if (s.len == 0) z.initial else s[s.len - 1].offset;
        }
        if (t < s[0].at) return z.initial;
        var lo: usize = 0;
        var hi: usize = s.len - 1;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (s[mid].at <= t) lo = mid else hi = mid;
        }
        return s[lo].offset;
    }
};

fn validName(name: Bytes) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '/') return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '/' and ch != '_' and ch != '-' and ch != '+') return false;
    return true;
}

pub const Dst = struct {
    gap: enum { shift, skip } = .shift,
    fold: enum { first, both } = .first,
};

pub fn resolve(z: *const Zone, w: i64, policy: Dst, out: *[2]i64) []i64 {
    const a = w - z.offsetAt(w - 86400);
    const b = w - z.offsetAt(w + 86400);
    var n: usize = 0;
    if (a + z.offsetAt(a) == w) {
        out[n] = a;
        n += 1;
    }
    if (b != a and b + z.offsetAt(b) == w and (n == 0 or policy.fold == .both)) {
        out[n] = b;
        n += 1;
    }
    if (n == 0 and policy.gap == .shift) {
        out[0] = a;
        n = 1;
    }
    if (n == 2 and out[0] > out[1]) std.mem.swap(i64, &out[0], &out[1]);
    return out[0..n];
}

test "civil round trip" {
    for ([_]i64{ -800000, -1, 0, 59, 11016, 20000, 2932896 }) |d| {
        const c = civilFromDays(d);
        try std.testing.expectEqual(d, daysFromCivil(c.year, c.month, c.day));
    }
    try std.testing.expectEqual(Civil{ .year = 2000, .month = 2, .day = 29 }, civilFromDays(11016));
    try std.testing.expectEqual(4, weekday(0));
}
