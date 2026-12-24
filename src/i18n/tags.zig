const std = @import("std");

pub const max_len = 35;

pub const Tag = struct {
    buf: [max_len]u8 = undefined,
    len: u8 = 0,

    pub fn slice(tag: *const Tag) []const u8 {
        return tag.buf[0..tag.len];
    }
};

const State = enum { extlang, script, region, variant };

pub fn canonical(input: []const u8) ?Tag {
    if (input.len == 0 or input.len > max_len) return null;
    var tag: Tag = .{};
    var parts = std.mem.splitAny(u8, input, "-_");
    const primary = parts.first();
    if (primary.len < 2 or primary.len > 8 or primary.len == 4 or !all(primary, std.ascii.isAlphabetic)) return null;
    append(&tag, primary, .lower);
    var state: State = .extlang;
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 8 or !all(part, std.ascii.isAlphanumeric)) return null;
        if (part.len == 1) {
            if (parts.peek() == null) return null;
            while (parts.next()) |rest| if (rest.len == 0 or rest.len > 8 or !all(rest, std.ascii.isAlphanumeric)) return null;
            break;
        }
        const alpha = all(part, std.ascii.isAlphabetic);
        if (part.len == 3 and alpha and state == .extlang) {
            append(&tag, part, .lower);
            state = .script;
        } else if (part.len == 4 and alpha and @backingInt(state) <= @backingInt(State.script)) {
            append(&tag, part, .title);
            state = .region;
        } else if (((part.len == 2 and alpha) or (part.len == 3 and all(part, std.ascii.isDigit))) and
            @backingInt(state) <= @backingInt(State.region))
        {
            append(&tag, part, .upper);
            state = .variant;
        } else if (part.len >= 5 or (part.len == 4 and std.ascii.isDigit(part[0]))) {
            append(&tag, part, .lower);
            state = .variant;
        } else return null;
    }
    return tag;
}

fn all(bytes: []const u8, comptime pred: fn (u8) bool) bool {
    for (bytes) |c| if (!pred(c)) return false;
    return true;
}

fn append(tag: *Tag, part: []const u8, case: enum { lower, upper, title }) void {
    if (tag.len != 0) {
        tag.buf[tag.len] = '-';
        tag.len += 1;
    }
    for (part, 0..) |c, i| tag.buf[tag.len + i] = switch (case) {
        .lower => std.ascii.toLower(c),
        .upper => std.ascii.toUpper(c),
        .title => if (i == 0) std.ascii.toUpper(c) else std.ascii.toLower(c),
    };
    tag.len += @intCast(part.len);
}

pub fn parent(tag: []const u8) ?[]const u8 {
    return tag[0 .. std.mem.findScalarLast(u8, tag, '-') orelse return null];
}

pub fn language(tag: []const u8) []const u8 {
    return tag[0 .. std.mem.findScalar(u8, tag, '-') orelse tag.len];
}

pub const Direction = enum {
    ltr,
    rtl,

    pub fn slice(d: Direction) []const u8 {
        return @tagName(d);
    }
};

const rtl_scripts = [_][]const u8{ "Adlm", "Arab", "Hebr", "Mand", "Mend", "Nkoo", "Rohg", "Samr", "Syrc", "Thaa" };
const rtl_languages = [_][]const u8{ "ar", "ckb", "dv", "fa", "he", "ks", "nqo", "ps", "sd", "syr", "ug", "ur", "yi" };

pub fn direction(tag: []const u8) Direction {
    var parts = std.mem.splitScalar(u8, tag, '-');
    const lang = parts.first();
    while (parts.next()) |part| if (part.len == 4 and std.ascii.isUpper(part[0])) {
        for (rtl_scripts) |s| if (std.mem.eql(u8, s, part)) return .rtl;
        return .ltr;
    };
    for (rtl_languages) |l| if (std.mem.eql(u8, l, lang)) return .rtl;
    return .ltr;
}

pub const Range = struct { tag: Tag, q: u16 };

pub fn acceptLanguage(header: []const u8, out: []Range) []Range {
    var n: usize = 0;
    var items = std.mem.splitScalar(u8, header, ',');
    while (items.next()) |item| {
        if (n == out.len) break;
        var params = std.mem.splitScalar(u8, item, ';');
        const tag = canonical(std.mem.trim(u8, params.first(), " \t")) orelse continue;
        var q: u16 = 1000;
        while (params.next()) |p| {
            const param = std.mem.trim(u8, p, " \t");
            if (param.len < 2 or !std.ascii.eqlIgnoreCase(param[0..2], "q=")) continue;
            q = quality(param[2..]) orelse 0;
        }
        if (q == 0) continue;
        out[n] = .{ .tag = tag, .q = q };
        n += 1;
    }
    std.sort.insertion(Range, out[0..n], {}, struct {
        fn more(_: void, a: Range, b: Range) bool {
            return a.q > b.q;
        }
    }.more);
    return out[0..n];
}

fn quality(text: []const u8) ?u16 {
    if (text.len == 0 or text.len > 5 or (text[0] != '0' and text[0] != '1')) return null;
    var value: u16 = @as(u16, text[0] - '0') * 1000;
    if (text.len == 1) return value;
    if (text[1] != '.') return null;
    var scale: u16 = 100;
    for (text[2..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value += (c - '0') * scale;
        scale /= 10;
    }
    return if (value > 1000) null else value;
}
