const std = @import("std");
const bazig = @import("bazig");
const Writer = std.Io.Writer;
pub const tags = @import("tags.zig");
pub const plural = @import("plural.zig");
pub const Format = @import("format.zig").Format;
pub const Formatted = @import("format.zig").Formatted;
pub const DateStyle = @import("dates.zig").DateStyle;
pub const Zone = @import("dates.zig").Zone;
const dates = @import("dates.zig");
const builtin_formats = @import("format.zig").builtin;

pub const Form = struct { exact: ?u64 = null, category: plural.Category = .other, text: []const u8 };
pub const Entry = union(enum) { none, text: []const u8, plural: []const Form };

pub const Catalog = struct {
    locales: []const []const u8,
    keys: []const []const u8,
    placeholders: []const []const []const u8,
    entries: []const []const Entry,
};

pub const max_args = 8;
pub const max_chain = 8;

pub const Value = union(enum) { text: []const u8, int: i64, formatted: Formatted };
/// Names and text values are borrowed by the Message built from them.
pub const Arg = struct { name: []const u8, value: Value };

/// The text and argument slices are borrowed: keep them valid while the message is used.
pub const Message = struct {
    text: []const u8,
    args: [max_args]Arg = undefined,
    len: u8 = 0,

    pub fn format(m: Message, out: *Writer) Writer.Error!void {
        return m.render(out, false);
    }

    /// HTML-escaped text.
    pub fn writeEscaped(m: Message, out: *Writer) Writer.Error!void {
        return m.render(out, true);
    }

    fn render(m: Message, out: *Writer, escape: bool) Writer.Error!void {
        const text = m.text;
        var start: usize = 0;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] != '{' and text[i] != '}') continue;
            try put(out, text[start..i], escape);
            if (i + 1 < text.len and text[i + 1] == text[i]) {
                try out.writeByte(text[i]);
                i += 1;
                start = i + 1;
                continue;
            }
            const end = std.mem.findScalarPos(u8, text, i, '}') orelse text.len;
            if (text[i] == '}' or end == text.len) {
                start = i;
                continue;
            }
            const name = text[i + 1 .. end];
            const found = for (m.args[0..m.len]) |arg| {
                if (std.mem.eql(u8, arg.name, name)) break arg.value;
            } else Value{ .text = text[i .. end + 1] };
            switch (found) {
                .text => |s| try put(out, s, escape),
                .int => |n| try out.print("{d}", .{n}),
                .formatted => |f| if (escape) try f.writeEscaped(out) else try f.format(out),
            }
            i = end;
            start = end + 1;
        }
        try put(out, text[start..], escape);
    }
};

fn put(out: *Writer, bytes: []const u8, escape: bool) Writer.Error!void {
    if (escape) try bazig.escape(bytes).format(out) else try out.writeAll(bytes);
}

pub fn value(v: anytype) Value {
    const T = @TypeOf(v);
    if (T == Formatted) return .{ .formatted = v };
    if (T == Value) return v;
    return switch (@typeInfo(T)) {
        .int, .comptime_int => .{ .int = @intCast(v) },
        else => .{ .text = v },
    };
}

/// Configuration is borrowed and read-only after startup, so one instance can serve concurrent
/// requests.
pub fn Translator(comptime catalog: Catalog) type {
    if (catalog.locales.len == 0 or catalog.locales.len > 255) @compileError("a catalog needs 1 to 255 locales");
    return struct {
        const Self = @This();

        fallbacks: []const [2][]const u8 = &.{},
        plurals: []const struct { []const u8, plural.Rule } = &.{},
        formats: []const struct { []const u8, Format } = &.{},
        /// Optional default display time zone; null formats timestamps in UTC.
        zone: ?*const Zone = null,

        pub const Locale = struct {
            chain: [max_chain]u8 = undefined,
            len: u8 = 0,

            pub fn tag(l: Locale) []const u8 {
                return catalog.locales[l.chain[0]];
            }

            pub fn direction(l: Locale) tags.Direction {
                return tags.direction(l.tag());
            }

            fn add(l: *Locale, index: u8) void {
                for (l.chain[0..l.len]) |seen| if (seen == index) return;
                if (l.len == max_chain) {
                    if (index == 0) l.chain[max_chain - 1] = 0;
                    return;
                }
                l.chain[l.len] = index;
                l.len += 1;
            }
        };

        pub fn default(_: *const Self) Locale {
            var l: Locale = .{};
            l.add(0);
            return l;
        }

        pub fn locale(self: *const Self, text: []const u8) ?Locale {
            const canonical = tags.canonical(text) orelse return null;
            var result: Locale = .{};
            var current: []const u8 = canonical.slice();
            for (0..16) |_| {
                for (catalog.locales, 0..) |name, i| if (std.ascii.eqlIgnoreCase(name, current)) result.add(@intCast(i));
                current = self.fallback(current) orelse break;
            }
            if (result.len == 0) return null;
            result.add(0);
            return result;
        }

        pub fn resolve(self: *const Self, text: []const u8) Locale {
            return self.locale(text) orelse self.default();
        }

        fn fallback(self: *const Self, tag: []const u8) ?[]const u8 {
            for (self.fallbacks) |pair| if (std.ascii.eqlIgnoreCase(pair[0], tag)) return pair[1];
            return tags.parent(tag);
        }

        pub fn negotiate(self: *const Self, header: []const u8) ?Locale {
            var ranges: [32]tags.Range = undefined;
            for (tags.acceptLanguage(header, &ranges)) |range| if (self.locale(range.tag.slice())) |l| return l;
            return null;
        }

        pub const Sources = struct {
            override: ?[]const u8 = null,
            url: ?[]const u8 = null,
            user: ?[]const u8 = null,
            cookie: ?[]const u8 = "locale",
            accept_language: bool = true,
        };

        pub fn select(self: *const Self, ctx: *const bazig.Context, sources: Sources) Locale {
            const cookie = if (sources.cookie) |name| ctx.cookie(name) else null;
            for ([_]?[]const u8{ sources.override, sources.url, sources.user, cookie }) |candidate|
                if (candidate) |text| if (self.locale(text)) |l| return l;
            if (sources.accept_language) if (ctx.header("accept-language")) |header|
                if (self.negotiate(header)) |l| return l;
            return self.default();
        }

        fn keyIndex(comptime key: []const u8) usize {
            const found = comptime blk: {
                @setEvalBranchQuota(100_000);
                break :blk std.sort.binarySearch([]const u8, catalog.keys, key, order);
            };
            return comptime found orelse @compileError("unknown translation key: " ++ key);
        }

        fn checkArgs(comptime key: []const u8, comptime names: []const []const u8) void {
            comptime {
                const declared = catalog.placeholders[keyIndex(key)];
                for (names) |name| for (declared) |d| {
                    if (std.mem.eql(u8, d, name)) break;
                } else @compileError("translation " ++ key ++ " has no placeholder {" ++ name ++ "}");
                for (declared) |d| for (names) |name| {
                    if (std.mem.eql(u8, d, name)) break;
                } else @compileError("translation " ++ key ++ " requires placeholder {" ++ d ++ "}");
            }
        }

        pub fn t(self: *const Self, l: Locale, comptime key: []const u8, args: anytype) Message {
            const names = @typeInfo(@TypeOf(args)).@"struct".field_names;
            comptime checkArgs(key, names);
            var list: [names.len]Arg = undefined;
            inline for (names, &list) |name, *arg| arg.* = .{ .name = name, .value = value(@field(args, name)) };
            return self.build(l, comptime keyIndex(key), &list) catch unreachable;
        }

        pub fn lookup(self: *const Self, l: Locale, key: []const u8, args: []const Arg) error{ MissingKey, MissingPlaceholder, InvalidCount }!Message {
            const k = std.sort.binarySearch([]const u8, catalog.keys, key, order) orelse return error.MissingKey;
            var kept: [max_args]Arg = undefined;
            var n: usize = 0;
            for (catalog.placeholders[k]) |name| {
                kept[n] = for (args) |arg| {
                    if (std.mem.eql(u8, arg.name, name)) break arg;
                } else return error.MissingPlaceholder;
                n += 1;
            }
            return self.build(l, k, kept[0..n]);
        }

        fn build(self: *const Self, l: Locale, k: usize, args: []const Arg) error{InvalidCount}!Message {
            var message: Message = .{ .text = "" };
            @memcpy(message.args[0..args.len], args);
            message.len = @intCast(args.len);
            for (l.chain[0..l.len]) |i| switch (catalog.entries[i][k]) {
                .none => {},
                .text => |text| {
                    message.text = text;
                    return message;
                },
                .plural => |forms| {
                    const count = for (args) |arg| {
                        if (std.mem.eql(u8, arg.name, "count") and arg.value == .int) break @abs(arg.value.int);
                    } else return error.InvalidCount;
                    const category = self.rule(tags.language(catalog.locales[i]))(count);
                    message.text = for (forms) |form| {
                        if (form.exact == count) break form.text;
                    } else for (forms) |form| {
                        if (form.exact == null and form.category == category) break form.text;
                    } else for (forms) |form| {
                        if (form.exact == null and form.category == .other) break form.text;
                    } else unreachable;
                    return message;
                },
            };
            unreachable;
        }

        pub fn rule(self: *const Self, language: []const u8) plural.Rule {
            for (self.plurals) |pair| if (std.mem.eql(u8, pair[0], language)) return pair[1];
            return plural.rule(language);
        }

        pub fn conventions(self: *const Self, l: Locale) Format {
            var current: ?[]const u8 = l.tag();
            while (current) |tag| : (current = tags.parent(tag)) {
                for (self.formats) |pair| if (std.ascii.eqlIgnoreCase(pair[0], tag)) return pair[1];
                for (builtin_formats) |pair| if (std.ascii.eqlIgnoreCase(pair[0], tag)) return pair[1];
            }
            return .{};
        }

        pub fn number(self: *const Self, l: Locale, v: i64, decimals: u8) Formatted {
            return .{ .conventions = self.conventions(l), .value = .{ .number = .{ .value = v, .decimals = decimals } } };
        }

        pub fn currency(self: *const Self, l: Locale, minor: i64, code: *const [3]u8) Formatted {
            return .{ .conventions = self.conventions(l), .value = .{ .currency = .{ .minor = minor, .code = code.* } } };
        }

        pub fn date(self: *const Self, l: Locale, year: u16, month: u8, day: u8) Formatted {
            return .{ .conventions = self.conventions(l), .value = .{ .date = .{ .year = year, .month = month, .day = day } } };
        }

        pub fn time(self: *const Self, l: Locale, hour: u8, minute: u8) Formatted {
            return .{ .conventions = self.conventions(l), .value = .{ .time = .{ .hour = hour, .minute = minute } } };
        }

        /// Format a Unix timestamp (seconds) in `self.zone` (or UTC) using localized month/weekday names.
        pub fn dateStyle(self: *const Self, l: Locale, unix_sec: i64, style: DateStyle) Formatted {
            return .{ .conventions = self.conventions(l), .value = .{ .styled_date = .{
                .lang = tags.language(l.tag()),
                .parts = dates.localParts(unix_sec, self.zone),
                .style = style,
            } } };
        }

        /// Format the local time of a Unix timestamp (seconds) in `self.zone` (or UTC).
        pub fn timeAt(self: *const Self, l: Locale, unix_sec: i64) Formatted {
            const parts = dates.localParts(unix_sec, self.zone);
            return self.time(l, parts.hour, parts.minute);
        }

        /// Format relative time between `when_sec` and `now_sec` in the reader's language. From 24 hours
        /// on it counts calendar days in `self.zone` (or UTC).
        pub fn ago(self: *const Self, l: Locale, when_sec: i64, now_sec: i64) Formatted {
            return .{ .conventions = self.conventions(l), .value = .{ .relative = .{
                .lang = tags.language(l.tag()),
                .when = when_sec,
                .now = now_sec,
                .days = dates.daysApart(when_sec, now_sec, self.zone),
            } } };
        }

        pub fn bind(self: *const Self, l: Locale) Bound {
            return .{ .translator = self, .locale = l };
        }

        /// Borrows the translator.
        pub const Bound = struct {
            translator: *const Self,
            locale: Locale,

            pub fn text(b: Bound, comptime key: []const u8) Message {
                return b.translator.t(b.locale, key, .{});
            }

            pub fn count(b: Bound, comptime key: []const u8, n: anytype) Message {
                return b.translator.t(b.locale, key, .{ .count = n });
            }

            pub fn arg(b: Bound, comptime key: []const u8, comptime name: []const u8, v: anytype) Message {
                comptime checkArgs(key, &.{name});
                const list = [1]Arg{.{ .name = name, .value = value(v) }};
                return b.translator.build(b.locale, comptime keyIndex(key), &list) catch unreachable;
            }

            pub fn lang(b: Bound) []const u8 {
                return b.locale.tag();
            }

            pub fn dir(b: Bound) []const u8 {
                return b.locale.direction().slice();
            }

            pub fn number(b: Bound, v: anytype, decimals: u8) Formatted {
                return b.translator.number(b.locale, @intCast(v), decimals);
            }

            pub fn currency(b: Bound, minor: anytype, code: *const [3]u8) Formatted {
                return b.translator.currency(b.locale, @intCast(minor), code);
            }

            pub fn date(b: Bound, unix_sec: i64, style: DateStyle) Formatted {
                return b.translator.dateStyle(b.locale, unix_sec, style);
            }

            pub fn time(b: Bound, unix_sec: i64) Formatted {
                return b.translator.timeAt(b.locale, unix_sec);
            }

            pub fn ago(b: Bound, when_sec: i64, now_sec: i64) Formatted {
                return b.translator.ago(b.locale, when_sec, now_sec);
            }
        };

        pub fn problem(self: *const Self, l: Locale, comptime T: type, p: bazig.Problem) Message {
            return self.describe(l, p.field, p.code, limits(T, p.field));
        }

        pub fn describe(self: *const Self, l: Locale, field: []const u8, code: []const u8, limit: Limits) Message {
            const p: bazig.Problem = .{ .field = field, .code = code };
            var buf: [320]u8 = undefined;
            const label = if (std.fmt.bufPrint(&buf, "validation.fields.{s}", .{p.field})) |key|
                if (self.lookup(l, key, &.{})) |m| m.text else |_| p.field
            else |_|
                p.field;
            var args: [3]Arg = undefined;
            var n: usize = 1;
            args[0] = .{ .name = "field", .value = .{ .text = label } };
            if (limit.min) |v| {
                args[n] = .{ .name = "min", .value = .{ .int = v } };
                n += 1;
            }
            if (limit.max) |v| {
                args[n] = .{ .name = "max", .value = .{ .int = v } };
                n += 1;
            }
            const suffixes: []const []const u8 = if (limit.string) &.{ ".string", "" } else &.{""};
            for (suffixes) |suffix| {
                const key = std.fmt.bufPrint(&buf, "validation.{s}{s}", .{ p.code, suffix }) catch continue;
                if (self.lookup(l, key, args[0..n])) |m| return m else |_| {}
            }
            _ = comptime keyIndex("validation.invalid");
            return self.lookup(l, "validation.invalid", args[0..n]) catch .{ .text = p.code };
        }

        pub fn read(self: *const Self, ctx: *bazig.Context, l: Locale, comptime T: type) !?T {
            switch (try bazig.validation.parse(ctx, T)) {
                .valid => |v| return v,
                .replied => return null,
                .invalid => |p| {
                    const message = try std.fmt.allocPrint(ctx.allocator(), "{f}", .{self.problem(l, T, p)});
                    ctx.status = .unprocessable_entity;
                    try ctx.json(.{ .field = p.field, .code = p.code, .message = message, .params = limits(T, p.field) });
                    return null;
                },
            }
        }
    };
}

fn order(key: []const u8, item: []const u8) std.math.Order {
    return std.mem.order(u8, key, item);
}

pub const Limits = bazig.validation.Limits;
pub const limits = bazig.validation.limits;
