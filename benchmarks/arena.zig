const std = @import("std");
const bazig = @import("bazig");

const two_digits =
    "0001020304050607080910111213141516171819" ++
    "2021222324252627282930313233343536373839" ++
    "4041424344454647484950515253545556575859" ++
    "6061626364656667686970717273747576777879" ++
    "8081828384858687888990919293949596979899";

inline fn writeU64(w: *std.Io.Writer, value: u64) !void {
    var buf: [20]u8 = undefined;
    var v = value;
    var pos: usize = 20;
    while (v >= 100) {
        const idx: usize = @intCast((v % 100) * 2);
        v /= 100;
        pos -= 2;
        buf[pos] = two_digits[idx];
        buf[pos + 1] = two_digits[idx + 1];
    }
    if (v < 10) {
        pos -= 1;
        buf[pos] = @as(u8, @intCast(v)) + '0';
    } else {
        const idx: usize = @intCast(v * 2);
        pos -= 2;
        buf[pos] = two_digits[idx];
        buf[pos + 1] = two_digits[idx + 1];
    }
    try w.writeAll(buf[pos..20]);
}

inline fn writeI64(w: *std.Io.Writer, value: i64) !void {
    if (value < 0) {
        try w.writeByte('-');
        try writeU64(w, @intCast(-@as(i128, value)));
    } else {
        try writeU64(w, @intCast(value));
    }
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        if (i > start) try w.writeAll(s[start..i]);
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => {
                const hex = "0123456789abcdef";
                try w.writeAll(&.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xf] });
            },
        }
        start = i + 1;
    }
    if (start < s.len) try w.writeAll(s[start..]);
    try w.writeByte('"');
}

const Number = union(enum) {
    int: i64,
    float: f64,

    fn fromJson(val: std.json.Value) !Number {
        return switch (val) {
            .integer => |n| .{ .int = n },
            .float => |f| .{ .float = f },
            else => error.InvalidDataset,
        };
    }

    fn writeJson(n: Number, w: *std.Io.Writer) !void {
        switch (n) {
            .int => |v| try writeI64(w, v),
            .float => |v| try std.json.Stringify.value(v, .{}, w),
        }
    }

    fn writeTotal(price: Number, qty: i64, mult: i64, w: *std.Io.Writer) !void {
        switch (price) {
            .int => |p| {
                const prod = @as(i128, p) * qty * mult;
                if (prod >= std.math.minInt(i64) and prod <= std.math.maxInt(i64)) {
                    try writeI64(w, @intCast(prod));
                } else {
                    try w.print("{d}", .{prod});
                }
            },
            .float => |p| try std.json.Stringify.value(p * @as(f64, @floatFromInt(qty)) * @as(f64, @floatFromInt(mult)), .{}, w),
        }
    }
};

const DatasetItem = struct {
    id: i64,
    name: []const u8,
    category: []const u8,
    price: Number,
    quantity: i64,
    active: bool,
    tags: []const []const u8,
    rating_score: Number,
    rating_count: i64,
};

const State = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    items: []const DatasetItem = &.{},

    fn load(gpa: std.mem.Allocator, io: std.Io, path: ?[]const u8) !State {
        var self: State = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer self.deinit();
        const file_path = path orelse return self;
        const raw = std.Io.Dir.cwd().readFileAlloc(io, file_path, self.arena.allocator(), .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return self,
            else => return err,
        };
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), raw, .{});
        if (parsed != .array) return error.InvalidDataset;
        const list = try self.arena.allocator().alloc(DatasetItem, parsed.array.items.len);
        for (parsed.array.items, 0..) |entry, i| {
            if (entry != .object) return error.InvalidDataset;
            const obj = entry.object;
            const tags_val = obj.get("tags") orelse return error.InvalidDataset;
            if (tags_val != .array) return error.InvalidDataset;
            const tags = try self.arena.allocator().alloc([]const u8, tags_val.array.items.len);
            for (tags_val.array.items, 0..) |tag, j| {
                if (tag != .string) return error.InvalidDataset;
                tags[j] = tag.string;
            }
            const rating_val = obj.get("rating") orelse return error.InvalidDataset;
            if (rating_val != .object) return error.InvalidDataset;
            list[i] = .{
                .id = (obj.get("id") orelse return error.InvalidDataset).integer,
                .name = (obj.get("name") orelse return error.InvalidDataset).string,
                .category = (obj.get("category") orelse return error.InvalidDataset).string,
                .price = try Number.fromJson(obj.get("price") orelse return error.InvalidDataset),
                .quantity = (obj.get("quantity") orelse return error.InvalidDataset).integer,
                .active = (obj.get("active") orelse return error.InvalidDataset).bool,
                .tags = tags,
                .rating_score = try Number.fromJson(rating_val.object.get("score") orelse return error.InvalidDataset),
                .rating_count = (rating_val.object.get("count") orelse return error.InvalidDataset).integer,
            };
        }
        self.items = list;
        return self;
    }

    fn deinit(self: *State) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn registerRoutes(app: *bazig.Application, state: *State) !void {
    try app.provide(state);
    try app.get("/baseline11", baseline);
    try app.route(.POST, "/baseline11", baseline);
    try app.get("/delay/:ms", delay);
    try app.route(.POST, "/echo", echo);
    try app.get("/json/:count", jsonItems);
    try app.route(.POST, "/json", jsonRoundTrip);
    app.finalize();
}

pub fn main(init: std.process.Init) !void {
    var cfg = try bazig.Config.fromEnv(init.environ_map);
    // Support up to 1 MiB bodies (JSON round-trip and 100 KB echo validation); untouched
    // pages stay unfaulted on Linux when workloads use small payloads.
    if (cfg.body_bytes < 1024 * 1024) cfg.body_bytes = 1024 * 1024;
    if (cfg.header_bytes < 16 * 1024) cfg.header_bytes = 16 * 1024;

    var state = try State.load(init.gpa, init.io, init.environ_map.get("BAZIG_DATASET") orelse "/data/dataset.json");
    defer state.deinit();

    var app = try bazig.Application.init(init.gpa, cfg);
    defer app.deinit();
    try registerRoutes(&app, &state);

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();

    var tls_app: ?bazig.Application = null;
    defer if (tls_app) |*a| a.deinit();
    var tls_server: ?*bazig.Server = null;
    defer if (tls_server) |s| s.deinit();

    if (bazig.tls_enabled) {
        if (init.environ_map.get("TLS_CERT")) |cert| if (init.environ_map.get("TLS_KEY")) |key| {
            var tls_cfg = cfg;
            const tls_port = if (init.environ_map.get("TLS_PORT")) |p|
                try std.fmt.parseInt(u16, p, 10)
            else
                8081;
            tls_cfg.address.setPort(tls_port);
            tls_cfg.tls = .{ .cert_file = cert, .key_file = key };
            tls_app = try bazig.Application.init(init.gpa, tls_cfg);
            try registerRoutes(&tls_app.?, &state);
            tls_server = try bazig.Server.start(&tls_app.?, init.io);
        };
    }

    var output: [512]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &output);
    try stdout.interface.print("http://{f}\n", .{server.address()});
    if (tls_server) |s| try stdout.interface.print("https://{f}\n", .{s.address()});
    try stdout.interface.flush();

    var buffer: [64]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    _ = input.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
}

fn baseline(ctx: *bazig.Context) !void {
    const query = try ctx.queryParams() orelse return;
    const args = switch (query.decode(struct { a: i64, b: i64 })) {
        .valid => |args| args,
        .invalid => return badRequest(ctx),
    };
    const body = if (ctx.body.len == 0) 0 else std.fmt.parseInt(i64, ctx.body, 10) catch return badRequest(ctx);
    const sum = @as(i128, args.a) + args.b + body;
    var buffer: [24]u8 = undefined;
    try ctx.text(try std.fmt.bufPrint(&buffer, "{d}", .{sum}));
}

fn finishDelay(ctx: *bazig.Context, ms: u32) !void {
    var buf: [16]u8 = undefined;
    try ctx.text(try std.fmt.bufPrint(&buf, "{d}", .{ms}));
}

fn delay(ctx: *bazig.Context) !void {
    const raw = ctx.param("ms") orelse return badRequest(ctx);
    const ms = std.fmt.parseInt(u32, raw, 10) catch return badRequest(ctx);
    if (ms == 0) return ctx.text("0");
    try ctx.deferAfter(ms, ms, finishDelay);
}

fn echo(ctx: *bazig.Context) !void {
    try ctx.response.sendAs(.ok, ctx.body, "application/octet-stream", null);
}

threadlocal var json_out_buf: [32 * 1024]u8 = undefined;

fn jsonItems(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    const raw_count = ctx.param("count") orelse return badRequest(ctx);
    const count = std.fmt.parseInt(usize, raw_count, 10) catch return badRequest(ctx);
    if (count > state.items.len) return badRequest(ctx);

    var m: i64 = 1;
    if (ctx.query.len > 0) {
        const query = try ctx.queryParams() orelse return;
        if (query.get("m")) |raw_m| {
            m = std.fmt.parseInt(i64, raw_m, 10) catch return badRequest(ctx);
        }
    }

    var w: std.Io.Writer = .fixed(&json_out_buf);
    try w.writeAll("{\"items\":[");
    for (state.items[0..count], 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"id\":");
        try writeI64(&w, item.id);
        try w.writeAll(",\"name\":");
        try writeJsonString(&w, item.name);
        try w.writeAll(",\"category\":");
        try writeJsonString(&w, item.category);
        try w.writeAll(",\"price\":");
        try item.price.writeJson(&w);
        try w.writeAll(",\"quantity\":");
        try writeI64(&w, item.quantity);
        try w.writeAll(",\"active\":");
        try w.writeAll(if (item.active) "true" else "false");
        try w.writeAll(",\"tags\":[");
        for (item.tags, 0..) |tag, j| {
            if (j > 0) try w.writeByte(',');
            try writeJsonString(&w, tag);
        }
        try w.writeAll("],\"rating\":{\"score\":");
        try item.rating_score.writeJson(&w);
        try w.writeAll(",\"count\":");
        try writeI64(&w, item.rating_count);
        try w.writeAll("},\"total\":");
        try Number.writeTotal(item.price, item.quantity, m, &w);
        try w.writeByte('}');
    }
    try w.writeAll("],\"count\":");
    try writeU64(&w, count);
    try w.writeByte('}');
    try ctx.sendCompressed(.ok, w.buffered(), "application/json");
}

fn transformArrays(val: *std.json.Value, k: usize, depth: usize) !void {
    if (depth > 64) return error.NestingTooDeep;
    switch (val.*) {
        .array => |*arr| {
            const items = arr.items;
            if (items.len >= 2) {
                std.mem.reverse(std.json.Value, items);
                const rot = k % items.len;
                if (rot > 0) std.mem.rotate(std.json.Value, items, items.len - rot);
            }
            for (items) |*child| try transformArrays(child, k, depth + 1);
        },
        .object => |*obj| {
            for (obj.values()) |*child| try transformArrays(child, k, depth + 1);
        },
        else => {},
    }
}

fn writeJsonValue(val: std.json.Value, w: *std.Io.Writer) !void {
    switch (val) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try writeI64(w, n),
        .float => |f| try std.json.Stringify.value(f, .{}, w),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeJsonString(w, s),
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonValue(item, w);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            try w.writeByte('{');
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |entry| : (i += 1) {
                if (i > 0) try w.writeByte(',');
                try writeJsonString(w, entry.key_ptr.*);
                try w.writeByte(':');
                try writeJsonValue(entry.value_ptr.*, w);
            }
            try w.writeByte('}');
        },
    }
}

threadlocal var json_arena_ready: bool = false;
threadlocal var json_arena: std.heap.ArenaAllocator = undefined;

fn jsonRoundTrip(ctx: *bazig.Context) !void {
    const state = try ctx.service(State);
    var k: usize = 0;
    if (ctx.query.len > 0) {
        const query = try ctx.queryParams() orelse return;
        if (query.get("k")) |raw_k| {
            k = std.fmt.parseInt(usize, raw_k, 10) catch return badRequest(ctx);
        }
    }
    if (ctx.body.len == 0) return badRequest(ctx);

    if (!json_arena_ready) {
        json_arena = std.heap.ArenaAllocator.init(state.gpa);
        json_arena_ready = true;
    }
    defer _ = json_arena.reset(.{ .retain_with_limit = 512 * 1024 });
    const alloc = json_arena.allocator();

    // Parse strictly into dynamic std.json.Value DOM; reject non-object/array roots per contract.
    var root = std.json.parseFromSliceLeaky(std.json.Value, alloc, ctx.body, .{
        .allocate = .alloc_if_needed,
        .max_value_len = 1024 * 1024,
        .duplicate_field_behavior = .@"error",
    }) catch return badRequest(ctx);
    if (root != .object and root != .array) return badRequest(ctx);

    transformArrays(&root, k, 0) catch return badRequest(ctx);

    var out: std.Io.Writer.Allocating = .init(alloc);
    try writeJsonValue(root, &out.writer);
    try ctx.response.sendAs(.ok, out.written(), "application/json", null);
}

fn badRequest(ctx: *bazig.Context) !void {
    ctx.status = .bad_request;
    try ctx.text("Bad Request");
}
