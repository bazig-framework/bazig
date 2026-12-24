//! Checks run one after another, each in its own concurrent task with its own deadline. A check
//! borrows whatever it probes, so give it a connection no other task uses while it runs.
const std = @import("std");
const Clock = @import("clock.zig").Clock;
const Io = std.Io;
const Bytes = []const u8;

pub const State = enum { ok, degraded, down };
pub const detail_bytes = 128;
pub const max_checks = 32;

pub const Check = struct {
    name: Bytes,
    critical: bool = true,
    timeout_ms: u32 = 2_000,
    ptr: *anyopaque,
    /// Never write secrets or personal data.
    call: *const fn (*anyopaque, Io, *Io.Writer) anyerror!State,

    pub const Options = struct { critical: bool = true, timeout_ms: u32 = 2_000 };

    /// Borrows `name` and `self` for every run.
    pub fn of(name: Bytes, comptime T: type, self: *T, opt: Options) Check {
        const Adapter = struct {
            fn call(ptr: *anyopaque, io: Io, detail: *Io.Writer) anyerror!State {
                const target: *T = @ptrCast(@alignCast(ptr));
                return target.health(io, detail);
            }
        };
        return .{ .name = name, .critical = opt.critical, .timeout_ms = opt.timeout_ms, .ptr = self, .call = Adapter.call };
    }
};

pub const Outcome = struct {
    name: Bytes,
    critical: bool,
    state: State = .down,
    duration_ms: i64 = 0,
    detail_buf: [detail_bytes]u8 = undefined,
    detail_len: u8 = 0,

    pub fn detail(o: *const Outcome) Bytes {
        return o.detail_buf[0..o.detail_len];
    }
};

/// Borrows check names and the caller's outcome storage.
pub const Report = struct {
    status: State,
    outcomes: []const Outcome,

    pub fn ready(r: Report) bool {
        return r.status != .down;
    }
};

/// Fails only for invalid input, cancellation of the caller, or an `io` without concurrency.
pub fn run(io: Io, clock: Clock, checks: []const Check, out: []Outcome) !Report {
    if (checks.len > out.len or checks.len > max_checks) return error.TooManyChecks;
    for (checks) |check| if (check.timeout_ms == 0) return error.InvalidCheck;
    var status: State = .ok;
    for (checks, out[0..checks.len]) |check, *o| {
        o.* = .{ .name = check.name, .critical = check.critical };
        const start = clock.monotonicMs();
        o.state = try probe(io, check, o);
        o.duration_ms = clock.monotonicMs() - start;
        const effect: State = if (o.state == .down and !check.critical) .degraded else o.state;
        if (@backingInt(effect) > @backingInt(status)) status = effect;
    }
    return .{ .status = status, .outcomes = out[0..checks.len] };
}

fn probe(io: Io, check: Check, o: *Outcome) !State {
    var w: Io.Writer = .fixed(&o.detail_buf);
    var done: Io.Event = .unset;
    var future = try io.concurrent(call, .{ io, check, &w, &done });
    done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(check.timeout_ms) } }) catch |err| {
        _ = future.cancel(io) catch {};
        if (err == error.Canceled) return err;
        return failed(o, err);
    };
    const state = future.await(io) catch |err| return failed(o, err);
    o.detail_len = @intCast(w.end);
    return state;
}

fn call(io: Io, check: Check, w: *Io.Writer, done: *Io.Event) anyerror!State {
    defer done.set(io);
    try io.checkCancel();
    return check.call(check.ptr, io, w);
}

fn failed(o: *Outcome, err: anyerror) State {
    const name = @errorName(err);
    o.detail_len = @intCast(@min(name.len, detail_bytes));
    @memcpy(o.detail_buf[0..o.detail_len], name[0..o.detail_len]);
    return .down;
}

/// Show checks or details only behind the application's own authorization.
pub const Disclosure = enum { status, checks, details };

pub fn writeText(r: Report, out: *Io.Writer) !void {
    try out.print("status={t}\n", .{r.status});
    for (r.outcomes) |*o| try out.print("check={s} state={t} critical={} duration_ms={d} detail={f}\n", .{ o.name, o.state, o.critical, o.duration_ms, std.json.fmt(o.detail(), .{}) });
}

pub fn writeJson(r: Report, out: *Io.Writer, show: Disclosure) !void {
    var jw: std.json.Stringify = .{ .writer = out };
    try jw.beginObject();
    try jw.objectField("status");
    try jw.write(r.status);
    if (show != .status) {
        try jw.objectField("checks");
        try jw.beginArray();
        for (r.outcomes) |*o| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(o.name);
            try jw.objectField("state");
            try jw.write(o.state);
            try jw.objectField("critical");
            try jw.write(o.critical);
            if (show == .details) {
                try jw.objectField("duration_ms");
                try jw.write(o.duration_ms);
                try jw.objectField("detail");
                try jw.write(o.detail());
            }
            try jw.endObject();
        }
        try jw.endArray();
    }
    try jw.endObject();
}

/// Writes the full report for operators, then returns error.Unhealthy when it is down.
pub fn command(io: Io, clock: Clock, checks: []const Check, args: []const Bytes, out: *Io.Writer) !void {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "health")) return error.UnknownCommand;
    if (args.len > 2 or (args.len == 2 and !std.mem.eql(u8, args[1], "--json"))) return error.InvalidOption;
    var outcomes: [max_checks]Outcome = undefined;
    const r = try run(io, clock, checks, &outcomes);
    if (args.len == 2) {
        try writeJson(r, out, .details);
        try out.writeAll("\n");
    } else try writeText(r, out);
    if (r.status == .down) return error.Unhealthy;
}

pub fn respond(ctx: anytype, r: Report, show: Disclosure) !void {
    ctx.status = if (r.status == .down) .service_unavailable else .ok;
    ctx.response.no_store = true;
    var buf: [1024]u8 = undefined;
    var stream = try ctx.response.begin(ctx.status, "application/json", &buf);
    try writeJson(r, &stream.writer, show);
    try stream.end();
}

pub fn live(ctx: anytype) !void {
    ctx.status = .ok;
    ctx.response.no_store = true;
    try ctx.json(.{ .status = "ok" });
}
