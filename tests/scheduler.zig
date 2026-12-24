const std = @import("std");
const t = std.testing;
const Io = std.Io;
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const services = @import("bazig_services");
const queue = @import("bazig_queue");
const scheduler = @import("bazig_scheduler");
const Cron = scheduler.Cron;
const Zone = scheduler.Zone;
const Schedule = scheduler.Schedule;

const new_york_tzif = @embedFile("zoneinfo/America/New_York");
const lord_howe_tzif = @embedFile("zoneinfo/Australia/Lord_Howe");

fn utc(y: i64, mo: u8, d: u8, h: i64, mi: i64) i64 {
    return (scheduler.time.daysFromCivil(y, mo, d) * 86400 + h * 3600 + mi * 60) * 1000;
}

fn nextCron(text: []const u8, zone: *const Zone, dst: scheduler.Dst, after: i64) !?i64 {
    return (Schedule{ .cron = try Cron.parse(text) }).next(zone, dst, after);
}

test "cron parses fields, names, steps and macros and rejects impossible dates" {
    const c = try Cron.parse("*/15 9-17 1,15 jan-mar MON-fri");
    try t.expectEqual(@as(u64, 1 | 1 << 15 | 1 << 30 | 1 << 45), c.minutes);
    try t.expectEqual(@as(u64, 0b1111_1111_1) << 9, c.hours);
    try t.expectEqual(@as(u64, 0b1110), c.months);
    try t.expectEqual(@as(u64, 0b0111110), c.weekdays);
    try t.expectEqual((try Cron.parse("0 0 * * 0")).weekdays, (try Cron.parse("0 0 * * 7")).weekdays);
    try t.expectEqual((try Cron.parse("0 * * * *")).minutes, (try Cron.parse("@hourly")).minutes);
    try t.expectEqual(@as(u64, 1 << 5 | 1 << 7 | 1 << 9), (try Cron.parse("5/2 0 * * *")).minutes & 0x3ff);
    _ = try Cron.parse("0 0 29 2 *");
    for ([_][]const u8{ "", "* * * *", "* * * * * *", "60 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "* * * * 8", "5-1 * * * *", "*/0 * * * *", "0 0 30 2 *", "0 0 31 4,6 *", "x * * * *", "1,,2 * * * *", "@reboot" }) |bad| {
        try t.expectError(error.InvalidCron, Cron.parse(bad));
    }
}

test "cron finds the next occurrence in UTC, leap days and either day field" {
    const z = &Zone.utc;
    try t.expectEqual(utc(2026, 12, 21, 9, 0), try nextCron("*/15 9-17 * * mon-fri", z, .{}, utc(2026, 12, 18, 17, 50)));
    try t.expectEqual(utc(2028, 2, 29, 0, 0), try nextCron("0 0 29 2 *", z, .{}, utc(2025, 3, 1, 0, 0)));
    try t.expectEqual(utc(2026, 12, 18, 0, 0), try nextCron("0 0 13 * fri", z, .{}, utc(2026, 12, 13, 0, 0)));
    try t.expectEqual(utc(2027, 4, 1, 0, 0), try nextCron("0 0 1 * */2", z, .{}, utc(2026, 12, 20, 0, 0)));
    try t.expectEqual(utc(2026, 12, 16, 10, 1), try nextCron("* * * * *", z, .{}, utc(2026, 12, 16, 10, 0) + 59_999));
    try t.expectEqual(utc(2026, 12, 16, 10, 0) + 30_000, (Schedule{ .every = .{ .seconds = 30 } }).next(z, .{}, utc(2026, 12, 16, 10, 0)));
}

test "IANA zones apply transitions and the footer rule after the table ends" {
    var ny = try Zone.parse(t.allocator, "America/New_York", new_york_tzif);
    defer ny.deinit(t.allocator);
    try t.expectEqual(-18000, ny.offsetAt(@divFloor(utc(2026, 1, 15, 12, 0), 1000)));
    try t.expectEqual(-14400, ny.offsetAt(@divFloor(utc(2026, 7, 15, 12, 0), 1000)));
    try t.expectEqual(-14400, ny.offsetAt(@divFloor(utc(2050, 7, 15, 12, 0), 1000)));
    try t.expectEqual(-18000, ny.offsetAt(@divFloor(utc(2050, 12, 15, 12, 0), 1000)));
    try t.expectEqual(-18000, ny.offsetAt(@divFloor(utc(2050, 3, 13, 7, 0), 1000) - 1));
    try t.expectEqual(-14400, ny.offsetAt(@divFloor(utc(2050, 3, 13, 7, 0), 1000)));

    var howe = try Zone.parse(t.allocator, "Australia/Lord_Howe", lord_howe_tzif);
    defer howe.deinit(t.allocator);
    for ([_]i64{ 2026, 2060 }) |year| {
        try t.expectEqual(39600, howe.offsetAt(@divFloor(utc(year, 1, 15, 0, 0), 1000)));
        try t.expectEqual(37800, howe.offsetAt(@divFloor(utc(year, 7, 15, 0, 0), 1000)));
    }
    const rule = try scheduler.Rule.parse("<+1030>-10:30<+11>-11,M10.1.0,M4.1.0");
    try t.expectEqual(37800, rule.std_offset);
    try t.expectEqual(39600, rule.dst.?.offset);
    try t.expectError(error.UnsupportedRule, scheduler.Rule.parse("EST5EDT,J60,J300"));
    try t.expectError(error.InvalidRule, scheduler.Rule.parse("E5"));
    try t.expectError(error.InvalidZone, Zone.parse(t.allocator, "x", "not tzif"));
}

test "zones load by name below a zoneinfo directory and reject path escapes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "America");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "America/New_York", .data = new_york_tzif });
    var ny = try Zone.load(t.allocator, t.io, tmp.dir, "America/New_York");
    defer ny.deinit(t.allocator);
    try t.expectEqualStrings("America/New_York", ny.name);
    for ([_][]const u8{ "../America/New_York", "/etc/localtime", "America\\New_York", "" }) |bad| try t.expectError(error.InvalidZone, Zone.load(t.allocator, t.io, tmp.dir, bad));
    try t.expectError(error.UnknownZone, Zone.load(t.allocator, t.io, tmp.dir, "Europe/Paris"));
}

test "daylight saving gaps shift or skip and repeated hours run once or twice" {
    var ny = try Zone.parse(t.allocator, "America/New_York", new_york_tzif);
    defer ny.deinit(t.allocator);
    const before_gap = utc(2026, 3, 8, 5, 0);
    try t.expectEqual(utc(2026, 3, 8, 7, 30), try nextCron("30 2 * * *", &ny, .{}, before_gap));
    try t.expectEqual(utc(2026, 3, 9, 6, 30), try nextCron("30 2 * * *", &ny, .{ .gap = .skip }, before_gap));
    var at = utc(2026, 3, 8, 6, 45);
    for ([_]i64{ utc(2026, 3, 8, 7, 0), utc(2026, 3, 8, 7, 30), utc(2026, 3, 8, 8, 0) }) |want| {
        at = (try nextCron("*/30 * * * *", &ny, .{}, at)).?;
        try t.expectEqual(want, at);
    }
    const before_fold = utc(2026, 11, 1, 4, 0);
    const first = (try nextCron("30 1 * * *", &ny, .{}, before_fold)).?;
    try t.expectEqual(utc(2026, 11, 1, 5, 30), first);
    try t.expectEqual(utc(2026, 11, 2, 6, 30), try nextCron("30 1 * * *", &ny, .{}, first));
    try t.expectEqual(utc(2026, 11, 1, 6, 30), try nextCron("30 1 * * *", &ny, .{ .fold = .both }, first));
    try t.expectEqual(utc(2026, 11, 1, 5, 45), try nextCron("0,45 1 * * *", &ny, .{ .fold = .both }, utc(2026, 11, 1, 5, 0)));
}

const State = struct {
    runs: u32 = 0,
    seen: [8]i64 = @splat(0),
    failures: u32 = 0,
    fail: ?anyerror = null,
    sleep_ms: i64 = 0,
    nested: ?*scheduler.Engine = null,
    nested_report: scheduler.Report = .{},
    stop: ?*scheduler.Engine = null,
    stop_after: u32 = 1,
    command: [32]u8 = undefined,
    command_len: usize = 0,
};

fn record(ctx: *scheduler.Context) !void {
    const s = ctx.state(State);
    if (s.runs < s.seen.len) s.seen[s.runs] = ctx.occurrence_ms;
    s.runs += 1;
    if (s.nested) |other| {
        s.nested = null;
        s.nested_report = try other.tick();
    }
    if (s.stop) |engine| if (s.runs >= s.stop_after) engine.stop();
    if (s.sleep_ms > 0) try ctx.io.sleep(.fromMilliseconds(s.sleep_ms), .awake);
    if (s.fail) |err| return err;
}

fn failed(ctx: *scheduler.Context, _: anyerror) void {
    ctx.state(State).failures += 1;
}

fn runCommand(ctx: *scheduler.Context, args: []const []const u8) !void {
    const s = ctx.state(State);
    const joined = try std.mem.join(ctx.allocator, " ", args);
    @memcpy(s.command[0..joined.len], joined);
    s.command_len = joined.len;
}

fn migrate(conn: db.Conn) !void {
    var out: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try db.migrate(conn, t.allocator, &.{scheduler.schema}, .up, &w);
}

fn historyCount(conn: db.Conn, status: []const u8) !i64 {
    var rows = try conn.query(if (conn.dialect == .postgres) "SELECT COUNT(*) FROM bazig_schedule_runs WHERE status=$1" else "SELECT COUNT(*) FROM bazig_schedule_runs WHERE status=?", &.{.{ .text = status }});
    defer rows.deinit();
    _ = try rows.next();
    return rows.int(0);
}

fn hourly(missed: scheduler.Missed, overlap: bool) [1]scheduler.Task {
    return .{.{ .name = "hourly", .schedule = .{ .cron = Cron.parse("0 * * * *") catch unreachable }, .action = .{ .call = record }, .missed = missed, .overlap = overlap }};
}
const start_ms = utc(2026, 12, 16, 10, 0) + 300;

fn engineExercise(conn: db.Conn) !void {
    try migrate(conn);
    var ca = services.FakeClock.init(start_ms);
    var cb = services.FakeClock.init(start_ms);
    var state = State{};
    const tasks = hourly(.run_once, false);
    var a = try scheduler.Engine.init(t.allocator, t.io, conn, ca.clock(), &tasks, .{ .state = &state });
    defer a.deinit();
    var b = try scheduler.Engine.init(t.allocator, t.io, conn, cb.clock(), &tasks, .{ .state = &state });
    defer b.deinit();

    try t.expectEqual(scheduler.Report{ .ran = 1 }, try a.tick());
    try t.expectEqual(utc(2026, 12, 16, 10, 0), state.seen[0]);
    try t.expectEqual(scheduler.Report{}, try b.tick());
    try t.expectEqual(scheduler.Report{}, try a.tick());

    try ca.advance(3 * 3_600_000);
    try cb.advance(3 * 3_600_000);
    try t.expectEqual(scheduler.Report{ .ran = 1, .missed = 2 }, try b.tick());
    try t.expectEqual(utc(2026, 12, 16, 13, 0), state.seen[1]);

    try ca.advance(3_600_000);
    try cb.advance(2 * 3_600_000);
    state.nested = &b;
    try t.expectEqual(scheduler.Report{ .ran = 1 }, try a.tick());
    try t.expectEqual(scheduler.Report{ .skipped = 1 }, state.nested_report);
    const s = (try a.status("hourly")).?;
    try t.expectEqual(3, s.runs);
    try t.expectEqual(2, s.missed);
    try t.expectEqual(1, s.skipped);
    try t.expectEqual(scheduler.RunStatus.ok, s.last_status);
    try t.expectEqual(utc(2026, 12, 16, 14, 0), s.last_ms);
    try t.expect(!s.running);
    try t.expectEqual(3, try historyCount(conn, "ok"));
    try t.expectEqual(1, try historyCount(conn, "overlap"));
}

test "the engine claims each occurrence once on SQLite" {
    var raw = try sqlite.Connection.open(":memory:", .{});
    defer raw.close();
    try engineExercise(raw.db());
}
test "the engine claims each occurrence once on PostgreSQL" {
    try @import("live_db.zig").run(.postgres, "scheduler", engineExercise);
}
test "the engine claims each occurrence once on MySQL" {
    try @import("live_db.zig").run(.mysql, "scheduler", engineExercise);
}

fn memory() !sqlite.Connection {
    var raw = try sqlite.Connection.open(":memory:", .{});
    errdefer raw.close();
    try migrate(raw.db());
    return raw;
}

test "allowed overlap runs while another process still runs the task" {
    var raw = try memory();
    defer raw.close();
    var ca = services.FakeClock.init(start_ms);
    var cb = services.FakeClock.init(start_ms + 3_600_000);
    var state = State{};
    const tasks = hourly(.skip, true);
    var a = try scheduler.Engine.init(t.allocator, t.io, raw.db(), ca.clock(), &tasks, .{ .state = &state });
    defer a.deinit();
    var b = try scheduler.Engine.init(t.allocator, t.io, raw.db(), cb.clock(), &tasks, .{ .state = &state });
    defer b.deinit();
    state.nested = &b;
    try t.expectEqual(scheduler.Report{ .ran = 1 }, try a.tick());
    try t.expectEqual(scheduler.Report{ .ran = 1 }, state.nested_report);
}

test "missed occurrences skip, run once or catch up within the cap" {
    const Case = struct { missed: scheduler.Missed, report: scheduler.Report, first: i64 };
    for ([_]Case{
        .{ .missed = .skip, .report = .{ .missed = 3 }, .first = 0 },
        .{ .missed = .run_once, .report = .{ .ran = 1, .missed = 2 }, .first = utc(2026, 12, 16, 13, 0) },
        .{ .missed = .{ .catch_up = 2 }, .report = .{ .ran = 2, .missed = 1 }, .first = utc(2026, 12, 16, 12, 0) },
        .{ .missed = .{ .catch_up = 9 }, .report = .{ .ran = 3 }, .first = utc(2026, 12, 16, 11, 0) },
    }) |case| {
        var raw = try memory();
        defer raw.close();
        var clock = services.FakeClock.init(start_ms);
        var state = State{};
        const tasks = hourly(case.missed, false);
        var e = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .state = &state });
        defer e.deinit();
        _ = try e.tick();
        try clock.advance(3 * 3_600_000 + 20 * 60_000);
        try t.expectEqual(case.report, try e.tick());
        try t.expectEqual(case.first, state.seen[1]);
        if (case.report.ran > 1) try t.expect(state.seen[1] < state.seen[2]);
    }
}

test "failures, deadlines and commands are recorded and reported" {
    var raw = try memory();
    defer raw.close();
    var clock = services.FakeClock.init(start_ms);
    var state = State{ .fail = error.Boom };
    const tasks = [_]scheduler.Task{
        .{ .name = "boom", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = record } },
        .{ .name = "report", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .command = &.{ "reports:send", "--daily" } } },
    };
    var e = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .state = &state, .commands = runCommand, .on_failure = failed });
    defer e.deinit();
    try t.expectEqual(scheduler.Report{ .ran = 2, .failed = 1 }, try e.tick());
    try t.expectEqual(1, state.failures);
    try t.expectEqualStrings("reports:send --daily", state.command[0..state.command_len]);
    const s = (try e.status("boom")).?;
    try t.expectEqual(scheduler.RunStatus.failed, s.last_status);
    try t.expectEqualStrings("Boom", s.lastError());
    try t.expectEqual(1, s.failures);

    var slow = State{ .sleep_ms = 10_000 };
    const late = [_]scheduler.Task{.{ .name = "slow", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = record }, .deadline_ms = 20 }};
    var d = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &late, .{ .state = &slow, .on_failure = failed });
    defer d.deinit();
    try t.expectEqual(scheduler.Report{ .ran = 1, .failed = 1 }, try d.tick());
    try t.expectEqual(1, slow.failures);
    const timed = (try d.status("slow")).?;
    try t.expectEqual(scheduler.RunStatus.timeout, timed.last_status);
    try t.expect(!timed.running);
}

const Publish = struct {
    pub const id = "report.publish";
    pub const version = 1;
    pub const Payload = struct { kind: []const u8 };
    pub fn handle(_: *queue.Context, _: Payload) !void {}
};
const Jobs = queue.Registry(.{Publish});

test "job actions dispatch a fixed payload through the configured queue" {
    var raw = try memory();
    defer raw.close();
    var clock = services.FakeClock.init(start_ms);
    var fake = queue.Fake.init(t.allocator, 8, 4096);
    defer fake.deinit();
    const tasks = [_]scheduler.Task{.{ .name = "publish", .schedule = .{ .every = .{ .minutes = 1 } }, .action = scheduler.Action.dispatch(Jobs, queue.Fake, Publish, .{ .kind = "daily" }, .{ .queue = "reports" }) }};
    try t.expectError(error.InvalidTask, scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{}));
    var e = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .queue = .of(&fake) });
    defer e.deinit();
    try t.expectEqual(scheduler.Report{ .ran = 1 }, try e.tick());
    try t.expectEqual(1, fake.count(Publish, "reports"));
    try t.expectEqualStrings("{\"kind\":\"daily\"}", fake.items.items[0].message.bytes);

    var wrong: u8 = 0;
    var m = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .queue = .of(&wrong) });
    defer m.deinit();
    try clock.advance(60_000);
    try t.expectEqual(scheduler.Report{ .ran = 1, .failed = 1 }, try m.tick());
    try t.expectEqualStrings("QueueMismatch", (try m.status("publish")).?.lastError());
}

test "startup validation rejects bad tasks" {
    var raw = try memory();
    defer raw.close();
    var clock = services.FakeClock.init(start_ms);
    const every: Schedule = .{ .every = .{ .minutes = 1 } };
    const Bad = struct { tasks: []const scheduler.Task, err: anyerror };
    for ([_]Bad{
        .{ .tasks = &.{ .{ .name = "a", .schedule = every, .action = .{ .call = record } }, .{ .name = "a", .schedule = every, .action = .{ .call = record } } }, .err = error.DuplicateTask },
        .{ .tasks = &.{.{ .name = "Bad Name", .schedule = every, .action = .{ .call = record } }}, .err = error.InvalidTask },
        .{ .tasks = &.{.{ .name = "a", .schedule = .{ .every = .{ .seconds = 0 } }, .action = .{ .call = record } }}, .err = error.InvalidTask },
        .{ .tasks = &.{.{ .name = "a", .schedule = every, .action = .{ .call = record }, .missed = .{ .catch_up = 0 } }}, .err = error.InvalidTask },
        .{ .tasks = &.{.{ .name = "a", .schedule = every, .action = .{ .call = record }, .deadline_ms = 0 }}, .err = error.InvalidTask },
        .{ .tasks = &.{.{ .name = "a", .schedule = every, .action = .{ .command = &.{"x"} } }}, .err = error.InvalidTask },
    }) |bad| try t.expectError(bad.err, scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), bad.tasks, .{}));
}

test "commands run, list and report status, and history is pruned" {
    var raw = try memory();
    defer raw.close();
    var ny = try Zone.parse(t.allocator, "America/New_York", new_york_tzif);
    defer ny.deinit(t.allocator);
    var clock = services.FakeClock.init(start_ms);
    var state = State{};
    const tasks = [_]scheduler.Task{
        .{ .name = "digest", .schedule = .{ .cron = try Cron.parse("0 9 * * mon-fri") }, .action = .{ .call = record }, .zone = &ny },
        .{ .name = "tick", .schedule = .{ .every = .{ .minutes = 5 } }, .action = .{ .call = record } },
    };
    var e = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .state = &state, .history_ms = 3_600_000 });
    defer e.deinit();
    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try e.command(&.{"schedule:run"}, &w);
    try t.expectEqualStrings("ran=1 failed=0 missed=0 skipped=0\n", w.buffered());
    w = .fixed(&buf);
    try e.command(&.{"schedule:list"}, &w);
    try t.expectEqualStrings(
        \\task=digest schedule="0 9 * * mon-fri" zone=America/New_York action=call next=2026-12-16T14:00:00Z
        \\task=tick schedule="every 5 minutes" zone=UTC action=call next=2026-12-16T10:05:00Z
        \\
    , w.buffered());
    w = .fixed(&buf);
    try e.command(&.{"schedule:status"}, &w);
    try t.expectEqualStrings(
        \\task=digest runs=0 failures=0 missed=0 skipped=0 running=false last_status=none last_error= last_duration_ms=0 last=none
        \\task=tick runs=1 failures=0 missed=0 skipped=0 running=false last_status=ok last_error= last_duration_ms=0 last=2026-12-16T10:00:00Z
        \\
    , w.buffered());
    try t.expectError(error.UnknownCommand, e.command(&.{"schedule:nope"}, &w));
    try t.expectError(error.InvalidOption, e.command(&.{ "schedule:work", "--forever" }, &w));
    try t.expectError(error.InvalidOption, e.command(&.{ "schedule:run", "--x" }, &w));

    try clock.advance(2 * 3_600_000);
    _ = try e.tick();
    var rows = try raw.db().query("SELECT COUNT(*) FROM bazig_schedule_runs", &.{});
    defer rows.deinit();
    _ = try rows.next();
    try t.expectEqual(1, try rows.int(0));
}

test "the resident loop sleeps until the next occurrence and stops on request" {
    var raw = try memory();
    defer raw.close();
    var state = State{};
    const tasks = [_]scheduler.Task{.{ .name = "second", .schedule = .{ .every = .{ .seconds = 1 } }, .action = .{ .call = record }, .grace_ms = 1000 }};
    var e = try scheduler.Engine.init(t.allocator, t.io, raw.db(), .system(t.io), &tasks, .{ .state = &state });
    defer e.deinit();
    state.stop = &e;
    state.stop_after = 2;
    var w: Io.Writer = .fixed(&.{});
    try e.command(&.{ "schedule:work", "--max-time=5" }, &w);
    try t.expectEqual(2, state.runs);
    try t.expectEqual(0, @mod(state.seen[0], 1000));
    try t.expectEqual(1000, state.seen[1] - state.seen[0]);
}

test "competing connections run a shared occurrence once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(t.allocator, ".zig-cache/tmp/{s}/schedule.db", .{tmp.sub_path}, 0);
    defer t.allocator.free(path);
    var conns: [2]sqlite.Connection = undefined;
    conns[0] = try sqlite.Connection.open(path, .{});
    defer conns[0].close();
    conns[1] = try sqlite.Connection.open(path, .{});
    defer conns[1].close();
    try migrate(conns[0].db());
    var clock = services.FakeClock.init(start_ms);
    var states = [_]State{ .{}, .{} };
    const tasks = [_]scheduler.Task{.{ .name = "shared", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = record } }};
    var engines: [2]scheduler.Engine = undefined;
    for (&engines, &conns, &states) |*e, *c, *s| e.* = try scheduler.Engine.init(t.allocator, t.io, c.db(), clock.clock(), &tasks, .{ .state = s });
    defer for (&engines) |*e| e.deinit();
    const Peer = struct {
        fn run(e: *scheduler.Engine, go: *Io.Event) anyerror!scheduler.Report {
            try go.wait(t.io);
            return e.tick();
        }
    };
    for (0..20) |_| {
        var go: Io.Event = .unset;
        var peer = try t.io.concurrent(Peer.run, .{ &engines[1], &go });
        defer _ = peer.cancel(t.io) catch {};
        go.set(t.io);
        const mine = try Peer.run(&engines[0], &go);
        const theirs = try peer.await(t.io);
        try t.expectEqual(1, mine.ran + theirs.ran);
        try clock.advance(60_000);
    }
    try t.expectEqual(20, states[0].runs + states[1].runs);
}

test "scheduler health reports unstarted, failed and overdue tasks" {
    var raw = try memory();
    defer raw.close();
    var clock = services.FakeClock.init(start_ms);
    var state = State{ .fail = error.Boom };
    const tasks = [_]scheduler.Task{
        .{ .name = "boom", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = record } },
        .{ .name = "fine", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = runFine } },
    };
    var engine = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .state = &state, .max_sleep_ms = 30_000 });
    defer engine.deinit();
    var probe = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .max_sleep_ms = 30_000 });
    defer probe.deinit();
    const checks = [_]services.health.Check{.of("scheduler", scheduler.Engine, &probe, .{})};
    var outcomes: [1]services.health.Outcome = undefined;

    var report = try services.health.run(t.io, clock.clock(), &checks, &outcomes);
    try t.expectEqual(.degraded, report.status);
    try t.expectEqualStrings("boom not started; fine not started", outcomes[0].detail());

    _ = try engine.tick();
    report = try services.health.run(t.io, clock.clock(), &checks, &outcomes);
    try t.expectEqual(.degraded, report.status);
    try t.expectEqualStrings("boom failed", outcomes[0].detail());

    try clock.advance(60_000 + 90_001);
    report = try services.health.run(t.io, clock.clock(), &checks, &outcomes);
    try t.expectEqual(.down, report.status);
    try t.expectEqualStrings("boom overdue; fine overdue", outcomes[0].detail());
}

fn runFine(_: *scheduler.Context) !void {}

const Logs = struct {
    var statuses: [4]scheduler.RunStatus = undefined;
    var n: usize = 0;
    fn observe(log: scheduler.TaskLog) void {
        statuses[n] = log.status;
        n += 1;
    }
};

test "structured task logs report each recorded run" {
    var raw = try memory();
    defer raw.close();
    var clock = services.FakeClock.init(start_ms);
    var state = State{ .fail = error.Boom };
    const tasks = [_]scheduler.Task{
        .{ .name = "boom", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = record } },
        .{ .name = "fine", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = runFine } },
    };
    var engine = try scheduler.Engine.init(t.allocator, t.io, raw.db(), clock.clock(), &tasks, .{ .state = &state, .observe = Logs.observe });
    defer engine.deinit();
    _ = try engine.tick();
    try t.expectEqualSlices(scheduler.RunStatus, &.{ .failed, .ok }, Logs.statuses[0..Logs.n]);
}
