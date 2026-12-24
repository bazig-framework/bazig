const std = @import("std");
const Writer = std.Io.Writer;

/// Separators are borrowed and should be static.
pub const Format = struct {
    decimal: []const u8 = ".",
    group: []const u8 = ",",
    date: enum { mdy, dmy, ymd } = .mdy,
    date_separator: u8 = '/',
    hour12: bool = true,
    currency_after: bool = false,
    currency_space: []const u8 = "",
};

const nnbsp = "\u{202F}";
const nbsp = "\u{00A0}";

pub const builtin = [_]struct { []const u8, Format }{
    .{ "en", .{} },
    .{ "en-GB", .{ .date = .dmy, .hour12 = false } },
    .{ "fr", .{ .decimal = ",", .group = nnbsp, .date = .dmy, .hour12 = false, .currency_after = true, .currency_space = nbsp } },
    .{ "fr-CA", .{ .decimal = ",", .group = nbsp, .date = .ymd, .date_separator = '-', .hour12 = false, .currency_after = true, .currency_space = nbsp } },
    .{ "de", .{ .decimal = ",", .group = ".", .date = .dmy, .date_separator = '.', .hour12 = false, .currency_after = true, .currency_space = nbsp } },
    .{ "es", .{ .decimal = ",", .group = ".", .date = .dmy, .hour12 = false, .currency_after = true, .currency_space = nbsp } },
    .{ "it", .{ .decimal = ",", .group = ".", .date = .dmy, .hour12 = false, .currency_after = true, .currency_space = nbsp } },
    .{ "pt", .{ .decimal = ",", .group = ".", .date = .dmy, .hour12 = false, .currency_after = true, .currency_space = nbsp } },
    .{ "nl", .{ .decimal = ",", .group = ".", .date = .dmy, .date_separator = '-', .hour12 = false } },
    .{ "ja", .{ .date = .ymd, .hour12 = false } },
    .{ "zh", .{ .date = .ymd, .hour12 = false } },
};

/// Fields are copied, except borrowed Format slices.
pub const Formatted = struct {
    conventions: Format,
    value: union(enum) {
        number: struct { value: i64, decimals: u8 },
        currency: struct { minor: i64, code: [3]u8 },
        date: struct { year: u16, month: u8, day: u8 },
        time: struct { hour: u8, minute: u8 },
    },

    pub fn format(f: Formatted, out: *Writer) Writer.Error!void {
        const c = f.conventions;
        switch (f.value) {
            .number => |n| try fixed(out, c, n.value, n.decimals),
            .currency => |m| {
                const known = currencySymbol(m.code);
                const symbol = known orelse &m.code;
                if (m.minor < 0) try out.writeByte('-');
                if (!c.currency_after) try out.print("{s}{s}", .{ symbol, if (known == null) nbsp else "" });
                try fixed(out, c, @intCast(@abs(m.minor)), currencyDecimals(m.code));
                if (c.currency_after) try out.print("{s}{s}", .{ c.currency_space, symbol });
            },
            .date => |d| switch (c.date) {
                .mdy => try out.print("{d}{c}{d}{c}{d}", .{ d.month, c.date_separator, d.day, c.date_separator, d.year }),
                .dmy => try out.print("{d:0>2}{c}{d:0>2}{c}{d}", .{ d.day, c.date_separator, d.month, c.date_separator, d.year }),
                .ymd => try out.print("{d}{c}{d:0>2}{c}{d:0>2}", .{ d.year, c.date_separator, d.month, c.date_separator, d.day }),
            },
            .time => |t| if (c.hour12) {
                const h = if (t.hour % 12 == 0) 12 else t.hour % 12;
                try out.print("{d}:{d:0>2}{s}{s}", .{ h, t.minute, nbsp, if (t.hour < 12) "AM" else "PM" });
            } else try out.print("{d:0>2}:{d:0>2}", .{ t.hour, t.minute }),
        }
    }

    /// HTML-escaped output for native templates.
    pub fn writeEscaped(f: Formatted, out: *Writer) Writer.Error!void {
        var buf: [128]u8 = undefined;
        var w = Writer.fixed(&buf);
        try f.format(&w);
        for (w.buffered()) |c| try switch (c) {
            '&' => out.writeAll("&amp;"),
            '<' => out.writeAll("&lt;"),
            '>' => out.writeAll("&gt;"),
            '"' => out.writeAll("&quot;"),
            '\'' => out.writeAll("&#39;"),
            else => out.writeByte(c),
        };
    }
};

fn fixed(out: *Writer, c: Format, value: i64, decimals: u8) Writer.Error!void {
    var digits: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{@abs(value)}) catch unreachable;
    const places = @min(decimals, 18);
    var padded: [48]u8 = @splat('0');
    const width = @max(text.len, places + 1);
    @memcpy(padded[width - text.len .. width], text);
    const whole = padded[0 .. width - places];
    if (value < 0) try out.writeByte('-');
    for (whole, 0..) |d, i| {
        if (i != 0 and (whole.len - i) % 3 == 0) try out.writeAll(c.group);
        try out.writeByte(d);
    }
    if (places != 0) try out.print("{s}{s}", .{ c.decimal, padded[width - places .. width] });
}

fn currencySymbol(code: [3]u8) ?[]const u8 {
    const symbols = .{ .{ "USD", "$" }, .{ "EUR", "€" }, .{ "GBP", "£" }, .{ "JPY", "¥" } };
    inline for (symbols) |pair| if (std.mem.eql(u8, &code, pair[0])) return pair[1];
    return null;
}

fn currencyDecimals(code: [3]u8) u8 {
    for ([_][]const u8{ "JPY", "KRW", "VND", "CLP", "ISK" }) |zero| if (std.mem.eql(u8, &code, zero)) return 0;
    return 2;
}
