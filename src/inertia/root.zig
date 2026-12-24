const std = @import("std");
const bazig = @import("bazig");
const Allocator = std.mem.Allocator;

pub const flash_cookie_name = "bazig_flash";

pub const Flash = struct {
    success: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    info: ?[]const u8 = null,
};

pub const FieldError = struct {
    field: []const u8,
    message: []const u8,
};

pub const ErrorBag = struct {
    bag: ?[]const u8 = null,
    items: []const FieldError = &.{},
};

/// All slices are allocated in the request arena (`ctx.allocator()`).
pub const Consumed = struct {
    flash: Flash = .{},
    errors: ErrorBag = .{},
};

pub fn isInertia(ctx: *const bazig.Context) bool {
    const value = ctx.header("x-inertia") orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t"), "true");
}

pub fn requestVersion(ctx: *const bazig.Context) ?[]const u8 {
    return ctx.header("x-inertia-version");
}

pub fn partialComponent(ctx: *const bazig.Context) ?[]const u8 {
    return ctx.header("x-inertia-partial-component");
}

pub fn partialOnly(ctx: *const bazig.Context) ?[]const u8 {
    return ctx.header("x-inertia-partial-data");
}

pub fn partialExcept(ctx: *const bazig.Context) ?[]const u8 {
    return ctx.header("x-inertia-partial-except");
}

pub fn errorBag(ctx: *const bazig.Context) ?[]const u8 {
    const raw = ctx.header("x-inertia-error-bag") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0 or trimmed.len > 64) return null;
    for (trimmed) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return null;
    return trimmed;
}

pub fn wants(ctx: *const bazig.Context, component: []const u8, key: []const u8) bool {
    return PartialFilter.fromContext(ctx, component).includes(key);
}

const PartialFilter = struct {
    only: ?[]const u8 = null,
    except: ?[]const u8 = null,

    fn fromContext(ctx: *const bazig.Context, component: []const u8) PartialFilter {
        if (!isInertia(ctx)) return .{};
        const target = partialComponent(ctx) orelse return .{};
        if (!std.mem.eql(u8, target, component)) return .{};
        return .{
            .only = partialOnly(ctx),
            .except = partialExcept(ctx),
        };
    }

    fn includes(self: PartialFilter, key: []const u8) bool {
        if (self.only) |list| {
            if (!listContains(list, key)) return false;
        }
        if (self.except) |list| {
            if (listContains(list, key)) return false;
        }
        return true;
    }

    fn listContains(csv: []const u8, key: []const u8) bool {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |item| {
            if (std.mem.eql(u8, std.mem.trim(u8, item, " \t"), key)) return true;
        }
        return false;
    }
};

/// Allocates nothing; returns a slice of `out`.
pub fn assetVersion(bytes: []const u8, out: *[16]u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    out.* = hex;
    return out[0..];
}

/// Escapes `<`, `>` and `&` as JSON `\u00xx` escapes so `</script>` can never close the tag.
pub fn writeRootElement(out: *std.Io.Writer, id: []const u8, page_json: []const u8) !void {
    try out.print("<script data-page=\"{f}\" type=\"application/json\">", .{bazig.escape(id)});
    for (page_json) |c| {
        switch (c) {
            '<' => try out.writeAll("\\u003c"),
            '>' => try out.writeAll("\\u003e"),
            '&' => try out.writeAll("\\u0026"),
            else => try out.writeByte(c),
        }
    }
    try out.print("</script><div id=\"{f}\"></div>", .{bazig.escape(id)});
}

pub fn location(ctx: *bazig.Context, url: []const u8) !void {
    if (url.len == 0 or url.len > 4096) return error.InvalidLocation;
    for (url) |c| if (c <= 32 or c >= 127) return error.InvalidLocation;
    if (isInertia(ctx)) {
        return ctx.response.sendWithHeaders(.conflict, "", "text/plain; charset=utf-8", &.{
            .{ .name = "x-inertia-location", .value = url },
            .{ .name = "vary", .value = "X-Inertia" },
        });
    }
    try ctx.response.sendAs(.see_other, "", "text/plain; charset=utf-8", url);
}

/// Owns stored strings with `gpa` until consumed by `take` or freed in `deinit`.
pub const FlashStore = struct {
    gpa: Allocator,
    mutex: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,
    max_entries: usize = 256,

    const Entry = struct {
        token: [32]u8,
        flash: OwnedFlash = .{},
        error_bag: ?[]u8 = null,
        errors: []OwnedFieldError = &.{},

        fn deinit(self: *Entry, gpa: Allocator) void {
            if (self.flash.success) |s| gpa.free(s);
            if (self.flash.@"error") |s| gpa.free(s);
            if (self.flash.info) |s| gpa.free(s);
            if (self.error_bag) |b| gpa.free(b);
            for (self.errors) |e| {
                gpa.free(e.field);
                gpa.free(e.message);
            }
            if (self.errors.len > 0) gpa.free(self.errors);
        }
    };

    const OwnedFlash = struct {
        success: ?[]u8 = null,
        @"error": ?[]u8 = null,
        info: ?[]u8 = null,
    };

    const OwnedFieldError = struct {
        field: []u8,
        message: []u8,
    };

    pub fn init(gpa: Allocator) FlashStore {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *FlashStore) void {
        for (self.entries.items) |*entry| entry.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn putFlash(self: *FlashStore, ctx: *bazig.Context, flash: Flash) !void {
        return self.put(ctx, flash, &.{});
    }

    pub fn putErrors(self: *FlashStore, ctx: *bazig.Context, errors: []const FieldError) !void {
        return self.put(ctx, .{}, errors);
    }

    pub fn put(self: *FlashStore, ctx: *bazig.Context, flash: Flash, errors: []const FieldError) !void {
        var raw: [16]u8 = undefined;
        ctx.io.random(&raw);
        const token = std.fmt.bytesToHex(raw, .lower);

        var entry: Entry = .{ .token = token };
        errdefer entry.deinit(self.gpa);

        if (flash.success) |s| entry.flash.success = try self.gpa.dupe(u8, s);
        if (flash.@"error") |s| entry.flash.@"error" = try self.gpa.dupe(u8, s);
        if (flash.info) |s| entry.flash.info = try self.gpa.dupe(u8, s);
        if (errorBag(ctx)) |bag| entry.error_bag = try self.gpa.dupe(u8, bag);

        if (errors.len > 0) {
            const list = try self.gpa.alloc(OwnedFieldError, errors.len);
            var filled: usize = 0;
            errdefer {
                for (list[0..filled]) |item| {
                    self.gpa.free(item.field);
                    self.gpa.free(item.message);
                }
                self.gpa.free(list);
            }
            for (errors, 0..) |item, i| {
                const f = try self.gpa.dupe(u8, item.field);
                errdefer self.gpa.free(f);
                const m = try self.gpa.dupe(u8, item.message);
                list[i] = .{ .field = f, .message = m };
                filled = i + 1;
            }
            entry.errors = list;
        }

        const cookie = try std.fmt.allocPrint(ctx.allocator(), "{s}={s}; Path=/; HttpOnly; SameSite=Lax", .{ flash_cookie_name, token[0..] });
        try ctx.setCookie(cookie);

        self.mutex.lockUncancelable(ctx.io);
        defer self.mutex.unlock(ctx.io);
        if (self.entries.items.len >= self.max_entries) {
            var oldest = self.entries.orderedRemove(0);
            oldest.deinit(self.gpa);
        }
        try self.entries.append(self.gpa, entry);
    }

    /// Copies strings into `ctx.allocator()` so they remain valid until the request ends.
    pub fn take(self: *FlashStore, ctx: *bazig.Context) !Consumed {
        const token = ctx.cookie(flash_cookie_name) orelse return .{};
        if (token.len != 32) return .{};

        var found: ?Entry = null;
        {
            self.mutex.lockUncancelable(ctx.io);
            defer self.mutex.unlock(ctx.io);
            for (self.entries.items, 0..) |entry, i| {
                if (std.mem.eql(u8, &entry.token, token)) {
                    found = self.entries.orderedRemove(i);
                    break;
                }
            }
        }
        var entry = found orelse return .{};
        defer entry.deinit(self.gpa);

        const arena = ctx.allocator();
        var out: Consumed = .{};
        if (entry.flash.success) |s| out.flash.success = try arena.dupe(u8, s);
        if (entry.flash.@"error") |s| out.flash.@"error" = try arena.dupe(u8, s);
        if (entry.flash.info) |s| out.flash.info = try arena.dupe(u8, s);
        if (entry.error_bag) |b| out.errors.bag = try arena.dupe(u8, b);

        if (entry.errors.len > 0) {
            const list = try arena.alloc(FieldError, entry.errors.len);
            for (entry.errors, list) |src, *dst| {
                dst.* = .{
                    .field = try arena.dupe(u8, src.field),
                    .message = try arena.dupe(u8, src.message),
                };
            }
            out.errors.items = list;
        }
        return out;
    }
};

/// Borrowed configuration; safe to share across concurrent requests.
pub const Adapter = struct {
    version: []const u8 = "",
    /// `page_json` is unescaped JSON; pass it to `writeRootElement` to escape safely.
    root: *const fn (*bazig.Context, *std.Io.Writer, []const u8) anyerror!void,
    /// Exceeding returns `error.PageTooLarge`.
    max_page_bytes: usize = 2 * 1024 * 1024,
    /// Exceeding returns `error.PageTooLarge`.
    max_html_bytes: usize = 4 * 1024 * 1024,

    pub fn RenderOptions(comptime Shared: type) type {
        return struct {
            shared: Shared = .{},
            errors: ErrorBag = .{},
        };
    }

    pub fn render(
        self: Adapter,
        ctx: *bazig.Context,
        component: []const u8,
        props: anytype,
        options: anytype,
    ) !void {
        const url = try requestUrl(ctx);
        const inertia_req = isInertia(ctx);

        if (inertia_req and ctx.method == .GET and self.version.len > 0) {
            const client_version = requestVersion(ctx);
            if (client_version == null or !std.mem.eql(u8, client_version.?, self.version)) {
                return ctx.response.sendWithHeaders(.conflict, "", "text/plain; charset=utf-8", &.{
                    .{ .name = "x-inertia-location", .value = url },
                    .{ .name = "vary", .value = "X-Inertia" },
                });
            }
        }

        const filter = PartialFilter.fromContext(ctx, component);
        const page_json = try self.serializePage(ctx.allocator(), component, url, props, options, filter);

        if (inertia_req) {
            return ctx.response.sendWithHeaders(ctx.status, page_json, "application/json", &.{
                .{ .name = "x-inertia", .value = "true" },
                .{ .name = "vary", .value = "X-Inertia" },
                .{ .name = "cache-control", .value = "no-store" },
            });
        }

        var html_buf: std.Io.Writer.Allocating = .init(ctx.allocator());
        defer html_buf.deinit();
        try self.root(ctx, &html_buf.writer, page_json);
        if (html_buf.written().len > self.max_html_bytes) return error.PageTooLarge;
        return ctx.response.sendWithHeaders(ctx.status, html_buf.written(), "text/html; charset=utf-8", &.{
            .{ .name = "vary", .value = "X-Inertia" },
        });
    }

    fn serializePage(
        self: Adapter,
        arena: Allocator,
        component: []const u8,
        url: []const u8,
        props: anytype,
        options: anytype,
        filter: PartialFilter,
    ) ![]const u8 {
        var buf: std.Io.Writer.Allocating = .init(arena);
        const w = &buf.writer;
        try w.writeAll("{\"component\":");
        try std.json.Stringify.value(component, .{}, w);
        try w.writeAll(",\"props\":{\"errors\":");

        const errors: ErrorBag = if (@hasField(@TypeOf(options), "errors")) options.errors else .{};
        try writeErrors(w, errors);

        const PropsType = @TypeOf(props);
        if (@hasField(@TypeOf(options), "shared")) {
            const shared = options.shared;
            const SharedType = @TypeOf(shared);
            inline for (@typeInfo(SharedType).@"struct".field_names) |name| {
                if (!@hasField(PropsType, name) and !std.mem.eql(u8, name, "errors")) {
                    if (filter.includes(name)) {
                        try w.writeByte(',');
                        try std.json.Stringify.value(name, .{}, w);
                        try w.writeByte(':');
                        try std.json.Stringify.value(@field(shared, name), .{}, w);
                        if (buf.written().len > self.max_page_bytes) return error.PageTooLarge;
                    }
                }
            }
        }

        inline for (@typeInfo(PropsType).@"struct".field_names) |name| {
            if (!std.mem.eql(u8, name, "errors") and filter.includes(name)) {
                try w.writeByte(',');
                try std.json.Stringify.value(name, .{}, w);
                try w.writeByte(':');
                try std.json.Stringify.value(@field(props, name), .{}, w);
                if (buf.written().len > self.max_page_bytes) return error.PageTooLarge;
            }
        }

        try w.writeAll("},\"url\":");
        try std.json.Stringify.value(url, .{}, w);
        try w.writeAll(",\"version\":");
        if (self.version.len > 0) {
            try std.json.Stringify.value(self.version, .{}, w);
        } else {
            try w.writeAll("null");
        }
        try w.writeByte('}');
        if (buf.written().len > self.max_page_bytes) return error.PageTooLarge;
        return buf.written();
    }
};

fn writeErrors(w: *std.Io.Writer, bag: ErrorBag) !void {
    if (bag.items.len == 0) return w.writeAll("{}");
    if (bag.bag) |name| {
        try w.writeByte('{');
        try std.json.Stringify.value(name, .{}, w);
        try w.writeByte(':');
    }
    try w.writeByte('{');
    for (bag.items, 0..) |item, i| {
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.value(item.field, .{}, w);
        try w.writeByte(':');
        try std.json.Stringify.value(item.message, .{}, w);
    }
    try w.writeByte('}');
    if (bag.bag != null) try w.writeByte('}');
}

fn requestUrl(ctx: *const bazig.Context) ![]const u8 {
    if (ctx.query.len == 0) return ctx.route.path;
    return std.fmt.allocPrint(ctx.allocator(), "{s}?{s}", .{ ctx.route.path, ctx.query });
}
