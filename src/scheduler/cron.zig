const std = @import("std");
const time = @import("bazig_services").time;
const Zone = time.Zone;
const Dst = time.Dst;
const Bytes = []const u8;

pub const Cron = struct {
    minutes: u64,
    hours: u64,
    days: u64,
    months: u64,
    weekdays: u64,
    any_day: bool,
    any_weekday: bool,
    /// Borrowed source, shown by schedule:list.
    text: Bytes,

    const months_names = [_]Bytes{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };
    const day_names = [_]Bytes{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };
    const macros = [_][2]Bytes{
        .{ "@yearly", "0 0 1 1 *" }, .{ "@annually", "0 0 1 1 *" }, .{ "@monthly", "0 0 1 * *" }, .{ "@weekly", "0 0 * * 0" },
        .{ "@daily", "0 0 * * *" },  .{ "@midnight", "0 0 * * *" }, .{ "@hourly", "0 * * * *" },
    };

    pub fn parse(text: Bytes) !Cron {
        var source = text;
        for (macros) |m| if (std.mem.eql(u8, text, m[0])) {
            source = m[1];
        };
        var it = std.mem.tokenizeScalar(u8, source, ' ');
        var f: [5]Bytes = undefined;
        for (&f) |*part| part.* = it.next() orelse return error.InvalidCron;
        if (it.next() != null) return error.InvalidCron;
        const weekdays = try field(f[4], 0, 7, &day_names);
        const c: Cron = .{
            .minutes = try field(f[0], 0, 59, &.{}),
            .hours = try field(f[1], 0, 23, &.{}),
            .days = try field(f[2], 1, 31, &.{}),
            .months = try field(f[3], 1, 12, &months_names),
            .weekdays = (weekdays | weekdays >> 7) & 0x7f,
            .any_day = f[2][0] == '*',
            .any_weekday = f[4][0] == '*',
            .text = text,
        };
        // Reject dates that never exist, such as 30 February, so next() cannot search in vain.
        if (c.any_weekday) {
            var possible = false;
            for (1..13) |m| if (c.months >> @intCast(m) & 1 != 0) {
                const longest = time.daysInMonth(2000, @intCast(m)); // a leap year allows 29 February
                const allowed = (@as(u64, 2) << @intCast(longest)) - 2;
                possible = possible or (c.days & allowed) != 0;
            };
            if (!possible) return error.InvalidCron;
        }
        return c;
    }

    fn field(s: Bytes, min: u8, max: u8, names: []const Bytes) !u64 {
        var bits: u64 = 0;
        var items = std.mem.splitScalar(u8, s, ',');
        while (items.next()) |item| {
            var range = item;
            var step: u8 = 1;
            const stepped = std.mem.findScalar(u8, item, '/');
            if (stepped) |i| {
                range = item[0..i];
                step = try value(item[i + 1 ..], 1, max, &.{});
            }
            var lo = min;
            var hi = max;
            if (!std.mem.eql(u8, range, "*")) {
                if (std.mem.findScalar(u8, range, '-')) |i| {
                    lo = try value(range[0..i], min, max, names);
                    hi = try value(range[i + 1 ..], min, max, names);
                } else {
                    lo = try value(range, min, max, names);
                    if (stepped == null) hi = lo;
                }
                if (lo > hi) return error.InvalidCron;
            }
            var v: u8 = lo;
            while (v <= hi) : (v += step) bits |= @as(u64, 1) << @intCast(v);
        }
        return bits;
    }

    fn value(s: Bytes, min: u8, max: u8, names: []const Bytes) !u8 {
        for (names, 0..) |name, i| if (std.ascii.eqlIgnoreCase(s, name)) return @intCast(i + @intFromBool(min == 1));
        if (s.len == 0 or s.len > 2) return error.InvalidCron;
        const n = std.fmt.parseInt(u8, s, 10) catch return error.InvalidCron;
        if (n < min or n > max) return error.InvalidCron;
        return n;
    }

    fn dayMatches(c: Cron, day: i64) bool {
        const date = time.civilFromDays(day);
        if (c.months >> @intCast(date.month) & 1 == 0) return false;
        const dom = c.days >> @intCast(date.day) & 1 != 0;
        const dow = c.weekdays >> @intCast(time.weekday(day)) & 1 != 0;
        return if (c.any_day or c.any_weekday) dom and dow else dom or dow;
    }

    pub fn next(c: Cron, zone: *const Zone, dst: Dst, after_ms: i64) ?i64 {
        const after = @divFloor(after_ms, 1000);
        const local = after + zone.offsetAt(after);
        // Offsets change by at most a few hours, so earlier wall times cannot map after `after`.
        const lower = local - 4 * 3600;
        var best: ?i64 = null;
        var best_wall: i64 = 0;
        var day = @divFloor(local, 86400) - 1;
        const last = day + 3000;
        while (day < last) : (day += 1) {
            if (!c.dayMatches(day)) continue;
            for (0..24) |h| {
                if (c.hours >> @intCast(h) & 1 == 0 or day * 86400 + @as(i64, @intCast(h * 3600 + 3540)) < lower) continue;
                for (0..60) |m| {
                    if (c.minutes >> @intCast(m) & 1 == 0) continue;
                    const w = day * 86400 + @as(i64, @intCast(h * 3600 + m * 60));
                    if (w < lower) continue;
                    if (best != null and w > best_wall + 3 * 3600) return best.? * 1000;
                    var out: [2]i64 = undefined;
                    for (time.resolve(zone, w, dst, &out)) |u| {
                        if (u <= after or (best != null and u >= best.?)) continue;
                        if (best == null) best_wall = w;
                        best = u;
                    }
                    if (best != null and best_wall == w and zone.offsetAt(w - 86400) == zone.offsetAt(w + 86400)) return best.? * 1000;
                }
            }
        }
        return if (best) |u| u * 1000 else null;
    }
};

pub const Every = union(enum) {
    seconds: u32,
    minutes: u32,
    hours: u32,
    days: u32,

    pub fn ms(e: Every) i64 {
        return switch (e) {
            .seconds => |n| @as(i64, n) * 1000,
            .minutes => |n| @as(i64, n) * 60_000,
            .hours => |n| @as(i64, n) * 3_600_000,
            .days => |n| @as(i64, n) * 86_400_000,
        };
    }
};

pub const Schedule = union(enum) {
    every: Every,
    cron: Cron,

    pub fn next(s: Schedule, zone: *const Zone, dst: Dst, after_ms: i64) ?i64 {
        return switch (s) {
            .every => |e| (@divFloor(after_ms, e.ms()) + 1) * e.ms(),
            .cron => |c| c.next(zone, dst, after_ms),
        };
    }

    pub fn write(s: Schedule, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (s) {
            .every => |e| switch (e) {
                inline else => |n, unit| try w.print("every {d} {s}", .{ n, @tagName(unit) }),
            },
            .cron => |c| try w.print("{s}", .{c.text}),
        }
    }
};
