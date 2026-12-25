//! A `Connection` owns a single heap-pinned network state so it can move freely into a `Pool`. Use
//! from one thread at a time. Column slices returned from `Rows` are borrowed until the next
//! `next()` or `deinit()`.
const std = @import("std");
const Io = std.Io;
const bazig = @import("bazig");
const bazig_db = @import("bazig_db");

pub const scram = @import("scram.zig");
pub const SslMode = bazig_db.SslMode;

const oid_bytea: u32 = 17;

const protocol_3_0: u32 = 3 << 16;
const ssl_request_code: u32 = 80877103;

const auth_ok: u32 = 0;
const auth_cleartext_password: u32 = 3;
const auth_sasl: u32 = 10;
const auth_sasl_continue: u32 = 11;
const auth_sasl_final: u32 = 12;

const default_max_message_bytes: usize = 64 * 1024 * 1024;

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 5432,
    user: []const u8 = "postgres",
    password: []const u8 = "",
    database: []const u8 = "postgres",
    sslmode: SslMode = .disable,
    /// Answer a cleartext password request from a non-loopback host without `verify_full`.
    /// Off by default: an attacker on the path could ask for the password in clear.
    allow_insecure_auth: bool = false,
    connect_timeout_ms: u32 = 5000,
    max_message_bytes: usize = default_max_message_bytes,

    /// Caller owns the returned string slices and releases them with `deinit(gpa)`.
    pub fn parseUrl(gpa: std.mem.Allocator, url: []const u8) !Config {
        const uri = try std.Uri.parse(url);
        if (!std.mem.eql(u8, uri.scheme, "postgres") and !std.mem.eql(u8, uri.scheme, "postgresql"))
            return error.InvalidUrl;
        const host = if (uri.host) |h| try decodeComponent(gpa, h) else return error.InvalidUrl;
        errdefer gpa.free(host);
        const user = if (uri.user) |u| try decodeComponent(gpa, u) else try gpa.dupe(u8, "postgres");
        errdefer gpa.free(user);
        const password = if (uri.password) |p| try decodeComponent(gpa, p) else try gpa.dupe(u8, "");
        errdefer gpa.free(password);
        const path_decoded = try decodeComponent(gpa, uri.path);
        defer gpa.free(path_decoded);
        const raw_path = std.mem.trimStart(u8, path_decoded, "/");
        const database = if (raw_path.len > 0) try gpa.dupe(u8, raw_path) else try gpa.dupe(u8, user);
        errdefer gpa.free(database);

        var sslmode: SslMode = .disable;
        var allow_insecure_auth = false;
        if (uri.query) |q| {
            const q_raw = switch (q) {
                .raw => |s| s,
                .percent_encoded => |s| s,
            };
            var pairs = std.mem.splitScalar(u8, q_raw, '&');
            while (pairs.next()) |pair| {
                var kv = std.mem.splitScalar(u8, pair, '=');
                const k = kv.first();
                const v = kv.rest();
                if (std.mem.eql(u8, k, "sslmode")) {
                    if (std.mem.eql(u8, v, "disable")) {
                        sslmode = .disable;
                    } else if (std.mem.eql(u8, v, "require")) {
                        sslmode = .require;
                    } else if (std.mem.eql(u8, v, "verify-full") or std.mem.eql(u8, v, "verify_full")) {
                        sslmode = .verify_full;
                    } else return error.InvalidUrl;
                } else if (std.mem.eql(u8, k, "allow_insecure_auth")) {
                    allow_insecure_auth = if (std.mem.eql(u8, v, "true")) true else if (std.mem.eql(u8, v, "false")) false else return error.InvalidUrl;
                }
            }
        }
        return .{
            .host = host,
            .port = uri.port orelse 5432,
            .user = user,
            .password = password,
            .database = database,
            .sslmode = sslmode,
            .allow_insecure_auth = allow_insecure_auth,
        };
    }

    pub fn clone(cfg: Config, gpa: std.mem.Allocator) !Config {
        const host = try gpa.dupe(u8, cfg.host);
        errdefer gpa.free(host);
        const user = try gpa.dupe(u8, cfg.user);
        errdefer gpa.free(user);
        const password = try gpa.dupe(u8, cfg.password);
        errdefer gpa.free(password);
        const database = try gpa.dupe(u8, cfg.database);
        return .{
            .host = host,
            .port = cfg.port,
            .user = user,
            .password = password,
            .database = database,
            .sslmode = cfg.sslmode,
            .allow_insecure_auth = cfg.allow_insecure_auth,
            .connect_timeout_ms = cfg.connect_timeout_ms,
            .max_message_bytes = cfg.max_message_bytes,
        };
    }

    pub fn deinit(cfg: *Config, gpa: std.mem.Allocator) void {
        gpa.free(cfg.host);
        gpa.free(cfg.user);
        gpa.free(cfg.password);
        gpa.free(cfg.database);
        cfg.* = undefined;
    }
};

fn decodeComponent(gpa: std.mem.Allocator, comp: std.Uri.Component) ![]u8 {
    return switch (comp) {
        .raw => |s| gpa.dupe(u8, s),
        .percent_encoded => |s| percentDecode(gpa, s),
    };
}

fn percentDecode(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const hi = std.fmt.charToDigit(input[i + 1], 16) catch return error.InvalidUrl;
            const lo = std.fmt.charToDigit(input[i + 2], 16) catch return error.InvalidUrl;
            try out.append(gpa, (hi << 4) | lo);
            i += 3;
        } else {
            try out.append(gpa, input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

const ColumnMeta = struct {
    name_start: usize,
    name_len: usize,
    oid: u32,
};

const Cell = struct {
    start: usize,
    len: usize,
    is_null: bool,
};

const Results = bazig_db.BufferedRows(State, ColumnMeta, Cell);

const State = struct {
    gpa: std.mem.Allocator,
    io: Io,
    transport: *bazig_db.Transport,
    max_message_bytes: usize,
    metrics: ?*bazig.metrics.Registry = null,
    faults: ?*bazig.testing.Faults = null,
    tx_status: u8 = 'I',
    last_changes: usize = 0,
    broken: bool = false,
    msg_buf: std.ArrayList(u8) = .empty,
    wire_buf: std.ArrayList(u8) = .empty,
    err_buf: std.ArrayList(u8) = .empty,
    columns: std.ArrayList(ColumnMeta) = .empty,
    col_names: std.ArrayList(u8) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    row_data: std.ArrayList(u8) = .empty,
    blob_scratch: std.ArrayList(u8) = .empty,
    row_count: usize = 0,
    results: Results = .{},

    fn clearResults(s: *State) void {
        s.col_names.clearRetainingCapacity();
        s.columns.clearRetainingCapacity();
        s.cells.clearRetainingCapacity();
        s.row_data.clearRetainingCapacity();
        s.blob_scratch.clearRetainingCapacity();
        s.row_count = 0;
        s.results.active = null;
    }

    fn deinit(s: *State) void {
        s.results.reset();
        s.columns.deinit(s.gpa);
        s.col_names.deinit(s.gpa);
        s.cells.deinit(s.gpa);
        s.row_data.deinit(s.gpa);
        s.blob_scratch.deinit(s.gpa);
        s.msg_buf.deinit(s.gpa);
        s.wire_buf.deinit(s.gpa);
        s.err_buf.deinit(s.gpa);
        s.transport.close(s.gpa, s.io);
        s.gpa.destroy(s);
    }

    fn readMsg(s: *State) bazig_db.Error!struct { tag: u8, payload: []const u8 } {
        const r = s.transport.reader();
        const tag = r.takeByte() catch |err| return s.ioFail(err);
        const len = r.takeInt(u32, .big) catch |err| return s.ioFail(err);
        if (len < 4) return s.protoFail();
        const payload_len: usize = len - 4;
        if (payload_len > s.max_message_bytes) return s.protoFail();
        s.msg_buf.clearRetainingCapacity();
        s.msg_buf.resize(s.gpa, payload_len) catch return error.OutOfMemory;
        r.readSliceAll(s.msg_buf.items) catch |err| return s.ioFail(err);
        return .{ .tag = tag, .payload = s.msg_buf.items };
    }

    fn ioFail(s: *State, err: anyerror) bazig_db.Error {
        s.broken = true;
        return switch (err) {
            error.Canceled => error.Canceled,
            else => error.ConnectionLost,
        };
    }

    fn protoFail(s: *State) bazig_db.Error {
        s.broken = true;
        return error.Protocol;
    }

    fn parseError(s: *State, payload: []const u8) bazig_db.Error {
        var code: []const u8 = "";
        var message: []const u8 = "PostgreSQL error";
        var i: usize = 0;
        while (i < payload.len and payload[i] != 0) {
            const field = payload[i];
            i += 1;
            const end = std.mem.findScalarPos(u8, payload, i, 0) orelse payload.len;
            const val = payload[i..end];
            if (field == 'C') code = val;
            if (field == 'M') message = val;
            i = @min(end + 1, payload.len);
        }
        s.err_buf.clearRetainingCapacity();
        s.err_buf.appendSlice(s.gpa, message) catch {};
        if (std.mem.startsWith(u8, code, "23")) return error.Constraint;
        if (std.mem.eql(u8, code, "40001") or std.mem.eql(u8, code, "40P01") or std.mem.eql(u8, code, "55P03")) return error.Busy;
        if (std.mem.startsWith(u8, code, "28")) return error.AuthFailed;
        if (std.mem.eql(u8, code, "08P01")) return error.BindingCount;
        return error.Driver;
    }

    fn writeStartup(s: *State, cfg: Config) !void {
        const w = s.transport.writer();
        if (cfg.sslmode != .disable) {
            try w.writeInt(u32, 8, .big);
            try w.writeInt(u32, ssl_request_code, .big);
            try s.transport.flush();
            const reply = try s.transport.reader().takeByte();
            if (reply != 'S') return error.AuthFailed;
            try s.transport.upgradeTls(s.gpa, s.io, cfg.host, cfg.sslmode);
        }

        const out = s.transport.writer();
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(s.gpa);
        try appendInt(&body, s.gpa, u32, protocol_3_0);
        try appendParam(&body, s.gpa, "user", cfg.user);
        try appendParam(&body, s.gpa, "database", cfg.database);
        try appendParam(&body, s.gpa, "client_encoding", "UTF8");
        try body.append(s.gpa, 0);

        try out.writeInt(u32, @intCast(body.items.len + 4), .big);
        try out.writeAll(body.items);
        try s.transport.flush();

        var scram_client: ?scram.Client = null;
        while (true) {
            const msg = try s.readMsg();
            switch (msg.tag) {
                'R' => {
                    if (msg.payload.len < 4) return s.protoFail();
                    const auth_kind = std.mem.readInt(u32, msg.payload[0..4], .big);
                    switch (auth_kind) {
                        auth_ok => {},
                        auth_cleartext_password => {
                            if (!bazig_db.mayRevealPassword(cfg.host, cfg.sslmode, cfg.allow_insecure_auth)) return error.InsecureAuth;
                            try writeTagged(s, 'p', cfg.password, true);
                        },
                        auth_sasl => {
                            if (std.mem.find(u8, msg.payload[4..], "SCRAM-SHA-256") == null) return error.AuthFailed;
                            scram_client = scram.Client.init(s.io);
                            var first_buf: [256]u8 = undefined;
                            const first = scram_client.?.firstMessage("", &first_buf) catch return error.AuthFailed;
                            try writeSaslInitial(s, "SCRAM-SHA-256", first);
                        },
                        auth_sasl_continue => {
                            const client = &(scram_client orelse return s.protoFail());
                            var final_buf: [256]u8 = undefined;
                            const reply_msg = client.step(cfg.password, msg.payload[4..], &final_buf) catch |err| switch (err) {
                                error.AuthFailed => return error.AuthFailed,
                                else => return s.protoFail(),
                            };
                            try writeTagged(s, 'p', reply_msg, false);
                        },
                        auth_sasl_final => {
                            const client = &(scram_client orelse return s.protoFail());
                            client.verifyServerFinal(msg.payload[4..]) catch |err| switch (err) {
                                error.AuthFailed => return error.AuthFailed,
                                else => return s.protoFail(),
                            };
                        },
                        else => return error.AuthFailed,
                    }
                },
                'E' => return s.parseError(msg.payload),
                'Z' => {
                    if (msg.payload.len != 1) return s.protoFail();
                    s.tx_status = msg.payload[0];
                    return;
                },
                'S', 'K', 'N' => {},
                else => return s.protoFail(),
            }
        }
    }

    fn runExtended(s: *State, sql: []const u8, params: []const bazig_db.Value, expect_no_rows: bool) bazig_db.Error!void {
        if (s.broken) return error.ConnectionLost;
        if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
        s.clearResults();
        s.last_changes = 0;

        s.wire_buf.clearRetainingCapacity();
        const wire = &s.wire_buf;

        {
            const start = wire.items.len;
            wire.appendSlice(s.gpa, &.{ 'P', 0, 0, 0, 0, 0 }) catch return error.OutOfMemory;
            wire.appendSlice(s.gpa, sql) catch return error.OutOfMemory;
            wire.append(s.gpa, 0) catch return error.OutOfMemory;
            const pcount = std.math.cast(u16, params.len) orelse return error.ValueTooLarge;
            appendInt(wire, s.gpa, u16, pcount) catch return error.OutOfMemory;
            for (params) |p| {
                const oid: u32 = if (p == .blob) oid_bytea else 0;
                appendInt(wire, s.gpa, u32, oid) catch return error.OutOfMemory;
            }
            patchLen(wire.items, start);
        }

        {
            const start = wire.items.len;
            wire.appendSlice(s.gpa, &.{ 'B', 0, 0, 0, 0, 0, 0 }) catch return error.OutOfMemory;
            const pcount = std.math.cast(u16, params.len) orelse return error.ValueTooLarge;
            appendInt(wire, s.gpa, u16, pcount) catch return error.OutOfMemory;
            for (params) |p| {
                const fmt: u16 = if (p == .blob) 1 else 0;
                appendInt(wire, s.gpa, u16, fmt) catch return error.OutOfMemory;
            }
            appendInt(wire, s.gpa, u16, pcount) catch return error.OutOfMemory;
            for (params) |p| {
                switch (p) {
                    .null => appendInt(wire, s.gpa, i32, -1) catch return error.OutOfMemory,
                    .bool => |v| {
                        const txt: []const u8 = if (v) "true" else "false";
                        appendInt(wire, s.gpa, i32, @intCast(txt.len)) catch return error.OutOfMemory;
                        wire.appendSlice(s.gpa, txt) catch return error.OutOfMemory;
                    },
                    .int => |v| {
                        var num: [32]u8 = undefined;
                        const txt = std.fmt.bufPrint(&num, "{d}", .{v}) catch unreachable;
                        appendInt(wire, s.gpa, i32, @intCast(txt.len)) catch return error.OutOfMemory;
                        wire.appendSlice(s.gpa, txt) catch return error.OutOfMemory;
                    },
                    .real => |v| {
                        var num: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
                        const txt = std.fmt.bufPrint(&num, "{d}", .{v}) catch unreachable;
                        appendInt(wire, s.gpa, i32, @intCast(txt.len)) catch return error.OutOfMemory;
                        wire.appendSlice(s.gpa, txt) catch return error.OutOfMemory;
                    },
                    .text, .blob => |bytes| {
                        const blen = std.math.cast(i32, bytes.len) orelse return error.ValueTooLarge;
                        appendInt(wire, s.gpa, i32, blen) catch return error.OutOfMemory;
                        wire.appendSlice(s.gpa, bytes) catch return error.OutOfMemory;
                    },
                }
            }
            appendInt(wire, s.gpa, u16, 1) catch return error.OutOfMemory;
            appendInt(wire, s.gpa, u16, 0) catch return error.OutOfMemory;
            patchLen(wire.items, start);
        }

        wire.appendSlice(s.gpa, &.{ 'D', 0, 0, 0, 6, 'P', 0 }) catch return error.OutOfMemory;
        wire.appendSlice(s.gpa, &.{ 'E', 0, 0, 0, 9, 0, 0, 0, 0, 0 }) catch return error.OutOfMemory;
        wire.appendSlice(s.gpa, &.{ 'S', 0, 0, 0, 4 }) catch return error.OutOfMemory;

        const out = s.transport.writer();
        out.writeAll(wire.items) catch |err| return s.ioFail(err);
        s.transport.flush() catch |err| return s.ioFail(err);

        var first_err: ?bazig_db.Error = null;
        while (true) {
            const msg = try s.readMsg();
            switch (msg.tag) {
                '1', '2', 'n', 'I', 'N', 'S', 'A' => {},
                'T' => s.parseRowDescription(msg.payload) catch |err| {
                    if (first_err == null) first_err = err;
                },
                'D' => {
                    if (expect_no_rows) {
                        if (first_err == null) first_err = error.UnexpectedRows;
                    } else {
                        s.parseDataRow(msg.payload) catch |err| {
                            if (first_err == null) first_err = err;
                        };
                    }
                },
                'C' => s.last_changes = parseCommandTag(msg.payload),
                'E' => {
                    const e = s.parseError(msg.payload);
                    if (first_err == null) first_err = e;
                },
                'Z' => {
                    if (msg.payload.len != 1) return s.protoFail();
                    s.tx_status = msg.payload[0];
                    if (first_err) |e| {
                        s.clearResults();
                        return e;
                    }
                    return;
                },
                else => return s.protoFail(),
            }
        }
    }

    fn runScript(s: *State, sql: []const u8) bazig_db.Error!void {
        if (s.broken) return error.ConnectionLost;
        if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
        s.clearResults();
        s.last_changes = 0;

        const out = s.transport.writer();
        const len = std.math.cast(u32, sql.len + 5) orelse return error.ValueTooLarge;
        out.writeByte('Q') catch |err| return s.ioFail(err);
        out.writeInt(u32, len, .big) catch |err| return s.ioFail(err);
        out.writeAll(sql) catch |err| return s.ioFail(err);
        out.writeByte(0) catch |err| return s.ioFail(err);
        s.transport.flush() catch |err| return s.ioFail(err);

        var first_err: ?bazig_db.Error = null;
        while (true) {
            const msg = try s.readMsg();
            switch (msg.tag) {
                'T', 'D', 'I', 'N', 'S', 'A' => {},
                'C' => s.last_changes = parseCommandTag(msg.payload),
                'E' => {
                    const e = s.parseError(msg.payload);
                    if (first_err == null) first_err = e;
                },
                'Z' => {
                    if (msg.payload.len != 1) return s.protoFail();
                    s.tx_status = msg.payload[0];
                    if (first_err) |e| return e;
                    return;
                },
                else => return s.protoFail(),
            }
        }
    }

    fn parseRowDescription(s: *State, payload: []const u8) bazig_db.Error!void {
        if (payload.len < 2) return s.protoFail();
        const count = std.mem.readInt(u16, payload[0..2], .big);
        var pos: usize = 2;
        for (0..count) |_| {
            const end = std.mem.findScalarPos(u8, payload, pos, 0) orelse return s.protoFail();
            if (end + 1 + 18 > payload.len) return s.protoFail();
            const name_slice = payload[pos..end];
            const name_start = s.col_names.items.len;
            s.col_names.appendSlice(s.gpa, name_slice) catch return error.OutOfMemory;
            const oid = std.mem.readInt(u32, payload[end + 7 ..][0..4], .big);
            s.columns.append(s.gpa, .{ .name_start = name_start, .name_len = name_slice.len, .oid = oid }) catch return error.OutOfMemory;
            pos = end + 1 + 18;
        }
    }

    fn parseDataRow(s: *State, payload: []const u8) bazig_db.Error!void {
        if (payload.len < 2) return s.protoFail();
        const count = std.mem.readInt(u16, payload[0..2], .big);
        if (count != s.columns.items.len) return s.protoFail();
        var pos: usize = 2;
        for (0..count) |_| {
            if (pos + 4 > payload.len) return s.protoFail();
            const raw_len = std.mem.readInt(i32, payload[pos..][0..4], .big);
            pos += 4;
            if (raw_len < 0) {
                s.cells.append(s.gpa, .{ .start = 0, .len = 0, .is_null = true }) catch return error.OutOfMemory;
            } else {
                const n: usize = @intCast(raw_len);
                if (pos + n > payload.len) return s.protoFail();
                const start = s.row_data.items.len;
                s.row_data.appendSlice(s.gpa, payload[pos .. pos + n]) catch return error.OutOfMemory;
                s.cells.append(s.gpa, .{ .start = start, .len = n, .is_null = false }) catch return error.OutOfMemory;
                pos += n;
            }
        }
        s.row_count += 1;
    }
};

fn appendParam(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, k: []const u8, v: []const u8) !void {
    try buf.appendSlice(gpa, k);
    try buf.append(gpa, 0);
    try buf.appendSlice(gpa, v);
    try buf.append(gpa, 0);
}

fn appendInt(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime T: type, val: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, val, .big);
    try buf.appendSlice(gpa, &bytes);
}

fn patchLen(items: []u8, start: usize) void {
    const len: u32 = @intCast(items.len - start - 1);
    std.mem.writeInt(u32, items[start + 1 ..][0..4], len, .big);
}

fn writeTagged(s: *State, tag: u8, payload: []const u8, nul: bool) !void {
    const out = s.transport.writer();
    try out.writeByte(tag);
    try out.writeInt(u32, @intCast(payload.len + 4 + @as(usize, if (nul) 1 else 0)), .big);
    try out.writeAll(payload);
    if (nul) try out.writeByte(0);
    try s.transport.flush();
}

fn writeSaslInitial(s: *State, mech: []const u8, data: []const u8) !void {
    const out = s.transport.writer();
    const len: u32 = @intCast(4 + mech.len + 1 + 4 + data.len);
    try out.writeByte('p');
    try out.writeInt(u32, len, .big);
    try out.writeAll(mech);
    try out.writeByte(0);
    try out.writeInt(i32, @intCast(data.len), .big);
    try out.writeAll(data);
    try s.transport.flush();
}

fn parseCommandTag(payload: []const u8) usize {
    const trimmed = std.mem.trimEnd(u8, payload, "\x00");
    const last_space = std.mem.lastIndexOfScalar(u8, trimmed, ' ') orelse return 0;
    return std.fmt.parseInt(usize, trimmed[last_space + 1 ..], 10) catch 0;
}

/// Owns one PostgreSQL connection handle. Use from one thread at a time and close once.
pub const Connection = struct {
    state: *State,

    pub fn connect(gpa: std.mem.Allocator, io: Io, config: Config) !Connection {
        const state = blk: {
            const transport = try bazig_db.Transport.connect(gpa, io, config.host, config.port, config.connect_timeout_ms, config.sslmode != .disable);
            errdefer transport.close(gpa, io);
            const s = try gpa.create(State);
            s.* = .{
                .gpa = gpa,
                .io = io,
                .transport = transport,
                .max_message_bytes = config.max_message_bytes,
            };
            break :blk s;
        };
        errdefer state.deinit();
        try state.writeStartup(config);
        return .{ .state = state };
    }

    pub fn close(conn: *Connection) void {
        if (!conn.state.broken) {
            const w = conn.state.transport.writer();
            w.writeAll(&.{ 'X', 0, 0, 0, 4 }) catch {};
            conn.state.transport.flush() catch {};
        }
        conn.state.deinit();
        conn.* = undefined;
    }

    pub fn db(conn: Connection) bazig_db.Conn {
        return .{ .ptr = conn.state, .dialect = .postgres, .vtable = &db_vtable, .metrics = conn.state.metrics, .faults = conn.state.faults };
    }

    pub fn inTransaction(conn: Connection) bool {
        return conn.state.tx_status == 'T' or conn.state.tx_status == 'E';
    }

    pub fn changes(conn: Connection) usize {
        return conn.state.last_changes;
    }

    pub fn errorMessage(conn: Connection) []const u8 {
        return conn.state.err_buf.items;
    }
};

const PoolDriver = struct {
    pub const Config = @import("root.zig").Config;
    pub const Connection = @import("root.zig").Connection;

    pub fn open(gpa: std.mem.Allocator, io: Io, cfg: @This().Config) !@This().Connection {
        return @This().Connection.connect(gpa, io, cfg);
    }

    pub fn close(conn: *@This().Connection) void {
        conn.close();
    }

    pub fn reset(conn: *@This().Connection) bool {
        if (conn.state.broken) return false;
        if (conn.inTransaction()) {
            conn.state.runExtended("ROLLBACK", &.{}, true) catch return false;
        }
        conn.state.results.reset();
        conn.state.clearResults();
        return !conn.state.broken;
    }

    pub fn deinitConfig(gpa: std.mem.Allocator, cfg: *@This().Config) void {
        cfg.deinit(gpa);
    }
};

/// Thread-safe bounded PostgreSQL connection pool. Copies `config` strings internally.
pub const Pool = struct {
    inner: bazig_db.Pool(PoolDriver),

    pub fn init(gpa: std.mem.Allocator, io: Io, config: Config, options: bazig_db.PoolOptions) !Pool {
        var owned = try config.clone(gpa);
        errdefer owned.deinit(gpa);
        return .{ .inner = try bazig_db.Pool(PoolDriver).init(gpa, io, owned, options) };
    }

    pub fn deinit(pool: *Pool) void {
        pool.inner.deinit();
    }

    pub fn acquire(pool: *Pool) !Connection {
        var conn = try pool.inner.acquire();
        conn.state.metrics = pool.inner.options.metrics;
        conn.state.faults = pool.inner.options.faults;
        if (conn.state.faults) |faults| faults.reopen(conn.state);
        return conn;
    }

    pub fn release(pool: *Pool, conn: Connection) void {
        if (conn.state.faults) |faults| faults.transaction(conn.state, null);
        pool.inner.release(conn);
    }
};

const rows_vtable: bazig_db.Rows.VTable = .{
    .deinit = Results.deinit,
    .next = Results.next,
    .columnCount = Results.columnCount,
    .columnName = Results.columnName,
    .isNull = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error!bool {
            return (try Results.currentCell(r, index)).is_null;
        }
    }.f,
    .boolean = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error!bool {
            const s = Results.owner(r);
            const cell = try Results.currentCell(r, index);
            if (cell.is_null) return error.ColumnType;
            const raw = s.row_data.items[cell.start .. cell.start + cell.len];
            if (std.mem.eql(u8, raw, "t") or std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1")) return true;
            if (std.mem.eql(u8, raw, "f") or std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0")) return false;
            return error.ColumnType;
        }
    }.f,
    .int = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error!i64 {
            const s = Results.owner(r);
            const cell = try Results.currentCell(r, index);
            if (cell.is_null) return error.ColumnType;
            const raw = s.row_data.items[cell.start .. cell.start + cell.len];
            return std.fmt.parseInt(i64, raw, 10) catch return error.ColumnType;
        }
    }.f,
    .real = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error!f64 {
            const s = Results.owner(r);
            const cell = try Results.currentCell(r, index);
            if (cell.is_null) return error.ColumnType;
            const raw = s.row_data.items[cell.start .. cell.start + cell.len];
            return std.fmt.parseFloat(f64, raw) catch return error.ColumnType;
        }
    }.f,
    .text = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error![]const u8 {
            const s = Results.owner(r);
            const cell = try Results.currentCell(r, index);
            if (cell.is_null) return error.ColumnType;
            return s.row_data.items[cell.start .. cell.start + cell.len];
        }
    }.f,
    .blob = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error![]const u8 {
            const s = Results.owner(r);
            const cell = try Results.currentCell(r, index);
            if (cell.is_null) return error.ColumnType;
            const raw = s.row_data.items[cell.start .. cell.start + cell.len];
            if (std.mem.startsWith(u8, raw, "\\x")) {
                const hex = raw[2..];
                if (hex.len % 2 != 0) return error.ColumnType;
                s.blob_scratch.clearRetainingCapacity();
                s.blob_scratch.resize(s.gpa, hex.len / 2) catch return error.OutOfMemory;
                for (0..hex.len / 2) |k| {
                    const hi = std.fmt.charToDigit(hex[k * 2], 16) catch return error.ColumnType;
                    const lo = std.fmt.charToDigit(hex[k * 2 + 1], 16) catch return error.ColumnType;
                    s.blob_scratch.items[k] = (hi << 4) | lo;
                }
                return s.blob_scratch.items;
            }
            return raw;
        }
    }.f,
};

const db_vtable: bazig_db.Conn.VTable = .{
    .query = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const bazig_db.Value) bazig_db.Error!bazig_db.Rows {
            const s: *State = @ptrCast(@alignCast(ptr));
            return Results.query(s, sql, params, State.runExtended, &rows_vtable);
        }
    }.f,
    .exec = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const bazig_db.Value) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            try s.runExtended(sql, params, true);
        }
    }.f,
    .script = struct {
        fn f(ptr: *anyopaque, sql: []const u8) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            try s.runScript(sql);
        }
    }.f,
    .begin = struct {
        fn f(ptr: *anyopaque) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            if (s.tx_status == 'T' or s.tx_status == 'E') return error.AlreadyInTransaction;
            try s.runExtended("BEGIN", &.{}, true);
        }
    }.f,
    .commit = struct {
        fn f(ptr: *anyopaque) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            try s.runExtended("COMMIT", &.{}, true);
        }
    }.f,
    .rollback = struct {
        fn f(ptr: *anyopaque) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            if (s.tx_status == 'T' or s.tx_status == 'E') try s.runExtended("ROLLBACK", &.{}, true);
        }
    }.f,
    .inTransaction = struct {
        fn f(ptr: *anyopaque) bool {
            const s: *const State = @ptrCast(@alignCast(ptr));
            return s.tx_status == 'T' or s.tx_status == 'E';
        }
    }.f,
    .changes = struct {
        fn f(ptr: *anyopaque) usize {
            const s: *const State = @ptrCast(@alignCast(ptr));
            return s.last_changes;
        }
    }.f,
    .lastInsertRowId = struct {
        fn f(_: *anyopaque) i64 {
            return 0;
        }
    }.f,
    .errorMessage = struct {
        fn f(ptr: *anyopaque) []const u8 {
            const s: *const State = @ptrCast(@alignCast(ptr));
            return s.err_buf.items;
        }
    }.f,
    .rowsOpen = struct {
        fn f(ptr: *anyopaque) bool {
            const s: *const State = @ptrCast(@alignCast(ptr));
            return s.results.active != null;
        }
    }.f,
};
