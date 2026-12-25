const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const redis = @This();

pub const Limits = struct {
    max_request_bytes: usize = 4 * 1024 * 1024,
    max_response_bytes: usize = 8 * 1024 * 1024,
    max_items: u32 = 65536,
    max_depth: u8 = 32,
    max_commands: u16 = 256,

    pub fn validate(l: Limits) !void {
        if (l.max_request_bytes == 0 or l.max_response_bytes == 0 or l.max_depth > 64 or l.max_items == 0 or l.max_commands == 0) return error.InvalidLimits;
    }
};

pub const Command = []const Bytes;
pub const Value = union(enum) {
    nil,
    string: Bytes,
    failure: Bytes,
    integer: i64,
    boolean: bool,
    double: f64,
    big_number: Bytes,
    verbatim: Bytes,
    array: []const Value,
    set: []const Value,
    map: []const Value,
};

pub const Reply = struct {
    arena: std.heap.ArenaAllocator,
    value: Value,
    pub fn deinit(reply: *Reply) void {
        reply.arena.deinit();
        reply.* = undefined;
    }
};

fn digits(n: usize) usize {
    return if (n == 0) 1 else std.math.log10_int(n) + 1;
}
fn length(cmd: Command, l: Limits) !usize {
    if (cmd.len == 0 or cmd[0].len == 0) return error.EmptyCommand;
    if (cmd.len > l.max_items) return error.TooManyItems;
    var size: usize = 3 + digits(cmd.len);
    for (cmd) |v| size +|= 5 + digits(v.len) +| v.len;
    if (size > l.max_request_bytes) return error.CommandTooLarge;
    return size;
}

pub fn writeCommand(w: *Io.Writer, cmd: Command, l: Limits) !void {
    _ = try length(cmd, l);
    try w.print("*{d}\r\n", .{cmd.len});
    for (cmd) |v| try w.print("$" ++ "{d}\r\n{s}\r\n", .{ v.len, v });
}

pub fn parse(gpa: Allocator, r: *Io.Reader, l: Limits) !Reply {
    try l.validate();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var p = Parser{ .r = r, .remaining = l.max_response_bytes, .items = l.max_items };
    const value = try p.read(arena.allocator(), l.max_depth);
    return .{ .arena = arena, .value = value };
}

fn decimal(s: Bytes) bool {
    const start: usize = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) 1 else 0;
    if (s.len <= start) return false;
    for (s[start..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

const Parser = struct {
    r: *Io.Reader,
    remaining: usize,
    items: u32,
    line_buf: [4096]u8 = undefined,

    fn consume(p: *Parser, n: usize) !void {
        if (n > p.remaining) return error.ResponseTooLarge;
        p.remaining -= n;
    }

    fn line(p: *Parser) !Bytes {
        var n: usize = 0;
        while (true) {
            try p.consume(1);
            const ch = try p.r.takeByte();
            if (ch == '\r') {
                try p.consume(1);
                if (try p.r.takeByte() != '\n') return error.Protocol;
                return p.line_buf[0..n];
            }
            if (ch == '\n') return error.Protocol;
            if (n == p.line_buf.len) return error.ResponseTooLarge;
            p.line_buf[n] = ch;
            n += 1;
        }
    }

    fn read(p: *Parser, a: Allocator, depth: u8) anyerror!Value {
        if (p.items == 0) return error.TooManyItems;
        p.items -= 1;
        try p.consume(1);
        const kind = try p.r.takeByte();
        const s = try p.line();
        switch (kind) {
            '+' => return .{ .string = try a.dupe(u8, s) },
            '-' => return .{ .failure = try a.dupe(u8, s) },
            '_' => return if (s.len == 0) .nil else error.Protocol,
            '#' => return if (std.mem.eql(u8, s, "t")) .{ .boolean = true } else if (std.mem.eql(u8, s, "f")) .{ .boolean = false } else error.Protocol,
            ':', '(' => {
                if (!decimal(s)) return error.Protocol;
                if (kind == '(') return .{ .big_number = try a.dupe(u8, s) };
                return .{ .integer = std.fmt.parseInt(i64, s, 10) catch return error.Protocol };
            },
            ',' => {
                if (std.mem.findScalar(u8, s, '_') != null) return error.Protocol;
                return .{ .double = std.fmt.parseFloat(f64, s) catch return error.Protocol };
            },
            '$', '!', '=', '*', '~', '%', '>' => {
                if ((kind == '$' or kind == '*') and std.mem.eql(u8, s, "-1")) return .nil;
                if (!decimal(s) or !std.ascii.isDigit(s[0])) return error.Protocol;
                const n = std.fmt.parseInt(usize, s, 10) catch return error.Protocol;
                if (kind == '$' or kind == '!' or kind == '=') {
                    try p.consume(n);
                    try p.consume(2);
                    const blob = try p.r.readAllocAll(a, n);
                    if (!std.mem.eql(u8, try p.r.takeArray(2), "\r\n")) return error.Protocol;
                    if (kind == '=' and (n < 4 or blob[3] != ':')) return error.Protocol;
                    return switch (kind) {
                        '$' => .{ .string = blob },
                        '!' => .{ .failure = blob },
                        else => .{ .verbatim = blob },
                    };
                }
                if (depth == 0) return error.TooDeep;
                const count = if (kind == '%') n *| 2 else n;
                if (count > p.items) return error.TooManyItems;
                if (count > p.remaining / 3) return error.ResponseTooLarge;
                const values = try a.alloc(Value, count);
                for (values) |*v| v.* = try p.read(a, depth - 1);
                return switch (kind) {
                    '*', '>' => .{ .array = values },
                    '~' => .{ .set = values },
                    else => .{ .map = values },
                };
            },
            else => return error.Protocol,
        }
    }
};

const db = @import("bazig_db");
const Faults = @import("bazig").testing.Faults;
pub const Config = struct {
    host: Bytes = "127.0.0.1",
    port: u16 = 6379,
    protocol: enum { resp2, resp3 } = .resp2,
    username: ?Bytes = null,
    password: ?Bytes = null,
    ssl_mode: db.SslMode = .disable,
    timeout_ms: u32 = 5000,
    limits: Limits = .{},

    pub fn validate(c: Config) !void {
        if (c.host.len == 0 or c.port == 0 or c.timeout_ms == 0 or (c.username != null and c.password == null)) return error.InvalidConfig;
        try c.limits.validate();
    }
};

pub const Pool = db.Pool(@This());

pub fn open(gpa: Allocator, io: Io, cfg: Config) !Connection {
    try cfg.validate();
    var conn = Connection{ .gpa = gpa, .io = io, .cfg = cfg };
    errdefer close(&conn);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    _ = try conn.execute(arena.allocator(), .connect, &.{});
    return conn;
}

pub fn close(c: *Connection) void {
    if (c.transport) |transport| transport.close(c.gpa, c.io);
    c.* = undefined;
}

pub fn reset(c: *Connection) bool {
    return c.transport != null and c.reusable;
}

pub fn setPoolFaults(c: *Connection, faults: ?*Faults) void { // internal
    c.faults = faults;
}

pub const Connection = struct {
    io: Io,
    gpa: Allocator,
    cfg: Config,
    transport: ?*db.Transport = null,
    reusable: bool = true,
    /// Tests only; borrowed. A pool sets it from `PoolOptions.faults`. See `bazig.testing.sweep`.
    faults: ?*Faults = null,

    const Mode = enum { connect, single, pipeline, transaction };

    fn execute(c: *Connection, a: Allocator, mode: Mode, cmds: []const Command) !Value {
        if (mode != .connect and c.transport == null) return error.Disconnected;
        const l = c.cfg.limits;
        if (cmds.len > l.max_commands) return error.TooManyCommands;
        var size: usize = 0;
        if (mode == .transaction) size = try length(&.{"MULTI"}, l) + try length(&.{"EXEC"}, l);
        for (cmds) |cmd| {
            size +|= try length(cmd, l);
            if (size > l.max_request_bytes) return error.CommandTooLarge;
            if (!stateless(cmd[0])) {
                if (mode == .transaction) return error.UnsupportedCommand;
                c.reusable = false;
            }
        }
        const lost = if (c.faults) |faults| switch (try c.inject(faults, if (mode == .single) cmds[0][0] else @tagName(mode))) {
            .none => false,
            .reply_lost => true,
            .busy => return c.refuse(a, mode, cmds.len),
        } else false;
        var done: Io.Event = .unset;
        var task = try c.io.concurrent(run, .{ c, a, mode, cmds, &done });
        errdefer c.disconnect();
        done.waitTimeout(c.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(c.cfg.timeout_ms) } }) catch |err| {
            _ = task.cancel(c.io) catch {};
            return err;
        };
        const value = try task.await(c.io);
        return if (lost) error.Timeout else value;
    }

    fn disconnect(c: *Connection) void {
        if (c.transport) |transport| transport.close(c.gpa, c.io);
        c.transport = null;
    }

    fn inject(c: *Connection, faults: *Faults, call_name: Bytes) !enum { none, busy, reply_lost } {
        errdefer c.disconnect();
        const owner = c.transport.?;
        const fault = faults.next(owner, call_name) catch return error.EndOfStream;
        // Disconnecting frees this address, and the next connection may reuse it.
        faults.reopen(owner);
        return switch (fault orelse return .none) {
            .busy => .busy,
            .reply_lost => .reply_lost,
            .dropped, .crash => error.EndOfStream,
        };
    }

    /// Answers like a server that is busy running a script.
    fn refuse(c: *Connection, a: Allocator, mode: Mode, count: usize) !Value {
        const failure: Value = .{ .failure = "BUSY Redis is busy running a script" };
        switch (mode) {
            .connect => unreachable,
            .single => return failure,
            .pipeline => {
                const values = try a.alloc(Value, count);
                @memset(values, failure);
                return .{ .array = values };
            },
            .transaction => {
                c.disconnect();
                return error.TransactionRejected;
            },
        }
    }

    // Unknown commands may change connection state. Never lend that socket again.
    fn stateless(name: Bytes) bool {
        for ([_]Bytes{ "GET", "SET", "DEL", "UNLINK", "MGET", "MSET", "GETDEL", "PING", "ECHO", "INCR", "DECR", "INCRBY", "DECRBY", "EXISTS", "EXPIRE", "PEXPIRE", "TTL", "PTTL", "EVAL", "EVALSHA", "HSET", "HGET", "SADD", "SMEMBERS", "SREM", "HGETALL", "HDEL", "LPUSH", "RPUSH", "LPOP", "RPOP" }) |safe| if (std.ascii.eqlIgnoreCase(name, safe)) return true;
        return false;
    }

    fn run(c: *Connection, a: Allocator, mode: Mode, cmds: []const Command, done: *Io.Event) anyerror!Value {
        defer done.set(c.io);
        const l = c.cfg.limits;
        if (mode == .connect) {
            const cfg = c.cfg;
            c.transport = try db.Transport.connect(c.gpa, c.io, cfg.host, cfg.port, cfg.timeout_ms, cfg.ssl_mode != .disable);
            const t = c.transport.?;
            if (cfg.ssl_mode != .disable) try t.upgradeTls(c.gpa, c.io, cfg.host, cfg.ssl_mode);
            var p = Parser{ .r = t.reader(), .remaining = l.max_response_bytes, .items = l.max_items };
            if (cfg.password) |pwd| {
                const auth: Command = if (cfg.username) |user| &.{ "AUTH", user, pwd } else &.{ "AUTH", pwd };
                try writeCommand(t.writer(), auth, l);
                try t.flush();
                if (!isString(try p.read(a, l.max_depth), "OK")) return error.AuthenticationFailed;
            }
            if (cfg.protocol == .resp3) {
                try writeCommand(t.writer(), &.{ "HELLO", "3" }, l);
                try t.flush();
                if (try p.read(a, l.max_depth) != .map) return error.Protocol;
            }
            return .nil;
        }
        const t = c.transport.?;
        const w = t.writer();
        var p = Parser{ .r = t.reader(), .remaining = l.max_response_bytes, .items = l.max_items };
        if (mode == .transaction) {
            try writeCommand(w, &.{"MULTI"}, l);
            try t.flush();
            if (!isString(try p.read(a, l.max_depth), "OK")) return error.TransactionRejected;
        }
        for (cmds) |cmd| try writeCommand(w, cmd, l);
        if (mode == .transaction) try writeCommand(w, &.{"EXEC"}, l);
        try t.flush();
        switch (mode) {
            .connect => unreachable,
            .single => return p.read(a, l.max_depth),
            .pipeline => {
                const values = try a.alloc(Value, cmds.len);
                for (values) |*v| v.* = try p.read(a, l.max_depth);
                return .{ .array = values };
            },
            .transaction => {
                for (cmds) |_| if (!isString(try p.read(a, l.max_depth), "QUEUED")) return error.TransactionRejected;
                const value = try p.read(a, l.max_depth);
                if (value != .array or value.array.len != cmds.len) return error.TransactionRejected;
                return value;
            },
        }
    }

    fn isString(value: Value, expected: Bytes) bool {
        return value == .string and std.mem.eql(u8, value.string, expected);
    }

    fn call(c: *Connection, gpa: Allocator, mode: Mode, cmds: []const Command) !Reply {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const value = try c.execute(arena.allocator(), mode, cmds);
        return .{ .arena = arena, .value = value };
    }

    pub fn command(c: *Connection, gpa: Allocator, cmd: Command) !Reply {
        return c.call(gpa, .single, &.{cmd});
    }
    pub fn pipeline(c: *Connection, gpa: Allocator, cmds: []const Command) !Reply {
        return c.call(gpa, .pipeline, cmds);
    }
    pub fn transaction(c: *Connection, gpa: Allocator, cmds: []const Command) !Reply {
        return c.call(gpa, .transaction, cmds);
    }

    pub fn eval(c: *Connection, gpa: Allocator, script: Bytes, keys: Command, args: Command) !Reply {
        const n = keys.len +| args.len +| 3;
        if (n > c.cfg.limits.max_items) return error.TooManyItems;
        const cmd = try gpa.alloc(Bytes, n);
        defer gpa.free(cmd);
        var buf: [20]u8 = undefined;
        cmd[0..3].* = .{ "EVAL", script, try std.fmt.bufPrint(&buf, "{d}", .{keys.len}) };
        @memcpy(cmd[3..][0..keys.len], keys);
        @memcpy(cmd[3 + keys.len ..], args);
        return c.command(gpa, cmd);
    }

    /// The caller owns the returned copy.
    pub fn get(c: *Connection, gpa: Allocator, key: Bytes) !?[]u8 {
        var reply = try c.command(gpa, &.{ "GET", key });
        defer reply.deinit();
        return switch (reply.value) {
            .nil => null,
            .string => |s| try gpa.dupe(u8, s),
            else => error.CommandFailed,
        };
    }

    pub fn set(c: *Connection, key: Bytes, value: Bytes, ttl_ms: ?u63) !void {
        if (ttl_ms == 0) return error.InvalidTtl;
        var buf: [20]u8 = undefined;
        const cmd: Command = if (ttl_ms) |ttl| &.{ "SET", key, value, "PX", try std.fmt.bufPrint(&buf, "{d}", .{ttl}) } else &.{ "SET", key, value };
        var reply = try c.command(c.gpa, cmd);
        defer reply.deinit();
        if (!isString(reply.value, "OK")) return error.CommandFailed;
    }
};

/// The reply's arena owns `channel` and `payload`.
pub const Message = struct {
    reply: Reply,
    channel: Bytes,
    payload: Bytes,

    pub fn deinit(m: *Message) void {
        m.reply.deinit();
    }
};

pub const Subscriber = struct {
    conn: Connection,

    /// `channels` is not retained.
    pub fn open(gpa: Allocator, io: Io, cfg: Config, channels: []const Bytes) !Subscriber {
        if (channels.len == 0) return error.EmptyCommand;
        var conn = try redis.open(gpa, io, cfg);
        errdefer redis.close(&conn);
        const pairs = try gpa.alloc([2]Bytes, channels.len);
        defer gpa.free(pairs);
        const cmds = try gpa.alloc(Command, channels.len);
        defer gpa.free(cmds);
        for (channels, pairs, cmds) |channel, *pair, *cmd| {
            pair.* = .{ "SUBSCRIBE", channel };
            cmd.* = pair;
        }
        var reply = try conn.pipeline(gpa, cmds);
        defer reply.deinit();
        for (reply.value.array) |v| {
            if (v != .array or v.array.len != 3 or !Connection.isString(v.array[0], "subscribe")) return error.SubscribeFailed;
        }
        return .{ .conn = conn };
    }

    /// After an error, including cancellation, the connection is closed and `next` returns
    /// `error.Disconnected`; open a new subscriber to resume.
    pub fn next(s: *Subscriber, gpa: Allocator) !Message {
        const transport = s.conn.transport orelse return error.Disconnected;
        errdefer {
            transport.close(s.conn.gpa, s.conn.io);
            s.conn.transport = null;
        }
        const l = s.conn.cfg.limits;
        while (true) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            var p = Parser{ .r = transport.reader(), .remaining = l.max_response_bytes, .items = l.max_items };
            const value = p.read(arena.allocator(), l.max_depth) catch |err| return switch (err) {
                error.ReadFailed => transport.stream_reader.err orelse err,
                else => err,
            };
            if (value == .array and value.array.len == 3 and Connection.isString(value.array[0], "message") and
                value.array[1] == .string and value.array[2] == .string)
                return .{ .reply = .{ .arena = arena, .value = value }, .channel = value.array[1].string, .payload = value.array[2].string };
            arena.deinit();
        }
    }

    pub fn deinit(s: *Subscriber) void {
        redis.close(&s.conn);
    }
};

pub const Store = @import("store.zig");
