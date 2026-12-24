const std = @import("std");

pub const Category = enum { zero, one, two, few, many, other };

pub const Rule = *const fn (n: u64) Category;

pub fn rule(lang: []const u8) Rule {
    const table = .{
        .{ &[_][]const u8{ "ja", "zh", "ko", "th", "vi", "id", "ms", "lo", "my", "km", "yue" }, &otherOnly },
        .{ &[_][]const u8{ "fr", "pt" }, &french },
        .{ &[_][]const u8{ "es", "it", "ca" }, &romance },
        .{ &[_][]const u8{"ar"}, &arabic },
        .{ &[_][]const u8{ "ru", "uk", "be" }, &eastSlavic },
        .{ &[_][]const u8{"pl"}, &polish },
        .{ &[_][]const u8{ "cs", "sk" }, &czech },
        .{ &[_][]const u8{"he"}, &hebrew },
    };
    inline for (table) |row| for (row[0]) |name| if (std.mem.eql(u8, name, lang)) return row[1];
    return &english;
}

fn english(n: u64) Category {
    return if (n == 1) .one else .other;
}

fn otherOnly(_: u64) Category {
    return .other;
}

fn million(n: u64) bool {
    return n != 0 and n % 1_000_000 == 0;
}

fn french(n: u64) Category {
    return if (n <= 1) .one else if (million(n)) .many else .other;
}

fn romance(n: u64) Category {
    return if (n == 1) .one else if (million(n)) .many else .other;
}

fn arabic(n: u64) Category {
    return switch (n) {
        0 => .zero,
        1 => .one,
        2 => .two,
        else => switch (n % 100) {
            3...10 => .few,
            11...99 => .many,
            else => .other,
        },
    };
}

fn slavicFew(n: u64) bool {
    return n % 10 >= 2 and n % 10 <= 4 and !(n % 100 >= 12 and n % 100 <= 14);
}

fn eastSlavic(n: u64) Category {
    if (n % 10 == 1 and n % 100 != 11) return .one;
    return if (slavicFew(n)) .few else .many;
}

fn polish(n: u64) Category {
    return if (n == 1) .one else if (slavicFew(n)) .few else .many;
}

fn czech(n: u64) Category {
    return if (n == 1) .one else if (n >= 2 and n <= 4) .few else .other;
}

fn hebrew(n: u64) Category {
    return if (n == 1) .one else if (n == 2) .two else .other;
}
