const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bazig = @import("bazig");
const db = @import("bazig_db");
const sqlite = @import("bazig_sqlite");
const storage = @import("bazig_storage");
const cache = @import("bazig_cache");
const queue = @import("bazig_queue");
const events = @import("bazig_events");
const mail = @import("bazig_mail");
const scheduler = @import("bazig_scheduler");
const services = @import("bazig_services");

var sink: usize = 0;

const Noop = struct {
    pub const id = "bench.noop";
    pub const version = 1;
    pub const Payload = struct { n: u32 };
    pub fn handle(_: *queue.Context, p: Payload) !void {
        sink +%= p.n;
    }
};
const Jobs = queue.Registry(.{Noop});

fn nsPerOp(io: Io, start: Io.Timestamp, ops: usize) u64 {
    const ns = start.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds();
    return @intCast(@divTrunc(@max(0, ns), @as(i128, @intCast(ops))));
}

fn report(out: *Io.Writer, name: []const u8, ops: usize, service_ns: u64, baseline: []const u8, baseline_ns: u64) !void {
    try out.print("{{\"bench\":\"{s}\",\"ops\":{d},\"ns_per_op\":{d},\"baseline\":\"{s}\",\"baseline_ns_per_op\":{d}}}\n", .{ name, ops, service_ns, baseline, baseline_ns });
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var buf: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &buf);
    const out = &stdout.interface;
    const clock = services.Clock.system(io);

    const dir_path = ".zig-cache/bench-services";
    Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try Io.Dir.cwd().createDirPath(io, dir_path);
    defer Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    const dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    try benchCache(io, gpa, clock, out);
    try benchStorage(io, gpa, dir, out);
    var raw = try sqlite.Connection.open(dir_path ++ "/bench.db", .{});
    defer raw.close();
    var log_buf: [1024]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buf);
    try db.migrate(raw.db(), gpa, &.{ queue.Sql.schema, queue.workers.schema, scheduler.schema }, .up, &log);
    try raw.db().script("CREATE TABLE raw_jobs (id INTEGER PRIMARY KEY, queue TEXT NOT NULL, payload BLOB NOT NULL)");
    const q = queue.Sql{ .conn = raw.db(), .gpa = gpa, .io = io, .clock = clock };
    try benchQueue(io, q, out);
    try benchWorker(io, q, out);
    try benchEvents(io, gpa, q, out);
    try benchMail(io, gpa, out);
    try benchScheduler(io, gpa, raw.db(), out);
    try benchHttpUnderLoad(io, gpa, dir_path ++ "/bench.db", q, out);
}

fn benchCache(io: Io, gpa: Allocator, clock: services.Clock, out: *Io.Writer) !void {
    const n = 20_000;
    var m = try cache.Memory.init(gpa, io, clock, .{ .max_entries = 1024, .max_bytes = 1024 * 1024 });
    defer m.deinit();
    var key: [16]u8 = undefined;
    var start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&key, "k{d}", .{i % 1000});
        try m.put(k, "value-bytes-0123456789", .{ .ttl_ms = 60_000 });
        const v = (try m.get(gpa, k)).?;
        sink +%= v.len;
        gpa.free(v);
    }
    const service = nsPerOp(io, start, n);

    // Baseline: a mutex-guarded hash map holding owned copies, without TTL, LRU or budgets.
    var map: std.StringHashMapUnmanaged([]u8) = .empty;
    defer {
        var it = map.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        map.deinit(gpa);
    }
    var mutex: Io.Mutex = .init;
    start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&key, "k{d}", .{i % 1000});
        mutex.lockUncancelable(io);
        const gop = try map.getOrPut(gpa, k);
        if (gop.found_existing) gpa.free(gop.value_ptr.*) else gop.key_ptr.* = try gpa.dupe(u8, k);
        gop.value_ptr.* = try gpa.dupe(u8, "value-bytes-0123456789");
        const v = try gpa.dupe(u8, map.get(k).?);
        mutex.unlock(io);
        sink +%= v.len;
        gpa.free(v);
    }
    try report(out, "cache.memory put+get", n, service, "mutex hash map", nsPerOp(io, start, n));
}

fn benchStorage(io: Io, gpa: Allocator, dir: Io.Dir, out: *Io.Writer) !void {
    const n = 300;
    const payload: [1024]u8 = @splat('x');
    var local = storage.Local{ .dir = dir, .io = io };
    const disk = local.disk();
    var key: [32]u8 = undefined;
    var start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&key, "objects/{d}", .{i % 50});
        try disk.put(k, &payload);
        const bytes = try disk.get(gpa, k, 4096);
        sink +%= bytes.len;
        gpa.free(bytes);
    }
    const service = nsPerOp(io, start, n);
    try dir.createDirPath(io, "raw");
    start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        const k = try std.fmt.bufPrint(&key, "raw/{d}", .{i % 50});
        try dir.writeFile(io, .{ .sub_path = k, .data = &payload });
        const bytes = try dir.readFileAlloc(io, k, gpa, .limited(4096));
        sink +%= bytes.len;
        gpa.free(bytes);
    }
    try report(out, "storage.local put+get 1KiB (atomic replace)", n, service, "Dir.writeFile+readFileAlloc", nsPerOp(io, start, n));
}

fn benchQueue(io: Io, q: queue.Sql, out: *Io.Writer) !void {
    const n = 1000;
    var start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        try Jobs.dispatch(&q, Noop, .{ .n = @intCast(i) }, .{ .queue = "bench" });
        var lease = (try q.reserve("bench", 30_000)).?;
        defer lease.deinit();
        try q.ack(&lease);
    }
    const service = nsPerOp(io, start, n);
    start = Io.Timestamp.now(io, .awake);
    for (0..n) |_| {
        try q.conn.exec("INSERT INTO raw_jobs (queue,payload) VALUES ('bench','{\"n\":1}')", &.{});
        var rows = try q.conn.query("SELECT id,payload FROM raw_jobs WHERE queue='bench' ORDER BY id LIMIT 1", &.{});
        _ = try rows.next();
        const id = try rows.int(0);
        rows.deinit();
        try q.conn.exec("DELETE FROM raw_jobs WHERE id=?", &.{.{ .int = id }});
    }
    try report(out, "queue.sql dispatch+reserve+ack", n, service, "raw insert+select+delete", nsPerOp(io, start, n));
}

fn benchWorker(io: Io, q: queue.Sql, out: *Io.Writer) !void {
    const n = 1000;
    for (0..n) |i| try Jobs.dispatch(&q, Noop, .{ .n = @intCast(i) }, .{ .queue = "work" });
    var worker = try queue.Worker(Jobs).init(q, null, .{ .name = "bench", .queues = &.{.{ .name = "work" }} });
    defer worker.deinit();
    var start = Io.Timestamp.now(io, .awake);
    try worker.run(.{ .stop_when_empty = true });
    const service = nsPerOp(io, start, n);
    for (0..n) |i| try Jobs.dispatch(&q, Noop, .{ .n = @intCast(i) }, .{ .queue = "work" });
    var scratch: [4096]u8 = undefined;
    start = Io.Timestamp.now(io, .awake);
    while (try q.reserve("work", 30_000)) |reserved| {
        var lease = reserved;
        defer lease.deinit();
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        var ctx = queue.Context{ .io = io, .allocator = fba.allocator() };
        try Jobs.run(&ctx, lease.message);
        try q.ack(&lease);
    }
    try report(out, "queue.worker run per job", n, service, "manual reserve+run+ack loop", nsPerOp(io, start, n));
}

const Counter = struct {
    n: usize = 0,
    pub fn handle(c: *Counter, e: Noop.Payload) !void {
        c.n +%= e.n;
    }
};

fn benchEvents(io: Io, gpa: Allocator, q: queue.Sql, out: *Io.Writer) !void {
    const n = 1000;
    var counter: Counter = .{};
    const bus = events.Bus(Noop.Payload){ .listeners = &.{ .sync(&counter, .{}), .sync(&counter, .{ .after_commit = true }) } };
    var start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        var tx = try events.Transaction.begin(q.conn, gpa, .{});
        defer tx.deinit();
        try bus.emit(.{ .n = @intCast(i) }, &tx);
        _ = try tx.commit();
    }
    const service = nsPerOp(io, start, n);
    start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        var tx = try q.conn.begin();
        defer tx.deinit();
        try counter.handle(.{ .n = @intCast(i) });
        try tx.commit();
        try counter.handle(.{ .n = @intCast(i) });
    }
    sink +%= counter.n;
    try report(out, "events.bus emit (sync + after_commit) in transaction", n, service, "direct calls around begin+commit", nsPerOp(io, start, n));
}

const Note = struct {
    name: []const u8,
    pub const id = "bench.note";
    pub fn subject(m: Note, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("Hello {s}", .{m.name});
    }
    pub fn html(m: Note, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("<p>Hello {f}, your report is ready.</p>", .{mail.escape(m.name)});
    }
};

const Encoder = struct {
    pub fn send(_: *Encoder, _: Allocator, io: Io, msg: *const mail.Message) !void {
        var buf: [1024]u8 = undefined;
        var discard: Io.Writer.Discarding = .init(&buf);
        try mail.write(io, &discard.writer, msg.*, .{ .now_s = 0, .seed = 1 });
        sink +%= @intCast(discard.fullCount());
    }
};

fn benchMail(io: Io, gpa: Allocator, out: *Io.Writer) !void {
    const n = 2000;
    var encoder: Encoder = .{};
    const mailer = mail.Mailer{ .transport = .of(Encoder, &encoder), .from = .{ .email = "bench@example.test" } };
    const to = [_]mail.Address{.{ .email = "ada@example.test" }};
    var start = Io.Timestamp.now(io, .awake);
    for (0..n) |_| try mailer.send(gpa, io, Note{ .name = "Ada" }, .{ .to = &to });
    const service = nsPerOp(io, start, n);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const msg = try mailer.render(arena.allocator(), Note{ .name = "Ada" }, .{ .to = &to });
    start = Io.Timestamp.now(io, .awake);
    for (0..n) |_| try encoder.send(gpa, io, &msg);
    try report(out, "mail.mailer render+encode", n, service, "encode prerendered message", nsPerOp(io, start, n));
}

fn tickTask(_: *scheduler.Context) !void {
    sink +%= 1;
}

fn benchScheduler(io: Io, gpa: Allocator, conn: db.Conn, out: *Io.Writer) !void {
    const n = 500;
    var fake = services.FakeClock.init(1_797_418_800_000);
    const tasks = [_]scheduler.Task{.{ .name = "bench", .schedule = .{ .every = .{ .minutes = 1 } }, .action = .{ .call = tickTask } }};
    var engine = try scheduler.Engine.init(gpa, io, conn, fake.clock(), &tasks, .{});
    defer engine.deinit();
    var ran: u32 = 0;
    const start = Io.Timestamp.now(io, .awake);
    for (0..n) |_| {
        ran += (try engine.tick()).ran;
        try fake.advance(60_000);
    }
    if (ran != n) return error.MissedOccurrences;
    const service = nsPerOp(io, start, n);
    try conn.script("CREATE TABLE raw_claims (name TEXT PRIMARY KEY, cursor INTEGER NOT NULL)");
    try conn.exec("INSERT INTO raw_claims VALUES ('bench',0)", &.{});
    const raw_start = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        try conn.exec("UPDATE raw_claims SET cursor=? WHERE name='bench' AND cursor<?", &.{ .{ .int = @intCast(i + 1) }, .{ .int = @intCast(i + 1) } });
        tickTask(undefined) catch {};
    }
    try report(out, "scheduler.engine tick per occurrence (claim+history)", n, service, "single conditional update", nsPerOp(io, raw_start, n));
}

const Web = struct {
    pool: sqlite.Pool,
    fn show(ctx: *bazig.Context) !void {
        const w = try ctx.service(Web);
        const conn = try w.pool.acquire();
        defer w.pool.release(conn);
        var rows = try conn.db().query("SELECT COUNT(*) FROM bazig_jobs", &.{});
        defer rows.deinit();
        _ = try rows.next();
        try ctx.json(.{ .jobs = try rows.int(0) });
    }
};

fn work(worker: *queue.Worker(Jobs)) anyerror!void {
    return worker.run(.{ .stop_when_empty = true });
}

fn benchHttpUnderLoad(io: Io, gpa: Allocator, path: [:0]const u8, q: queue.Sql, out: *Io.Writer) !void {
    var web: Web = .{ .pool = try sqlite.Pool.init(gpa, io, path, .{ .size = 1 }) };
    defer web.pool.deinit();
    var app = try bazig.Application.init(gpa, .{});
    defer app.deinit();
    try app.provide(&web);
    try app.get("/", Web.show);
    app.finalize();
    const client = bazig.testing.Client.init(&app, gpa, io);
    const samples = try gpa.alloc(u64, 1 << 20);
    defer gpa.free(samples);
    var idle: Latency = undefined;
    try latency(io, client, samples, &idle);

    for (0..20_000) |i| try Jobs.dispatch(&q, Noop, .{ .n = @intCast(i) }, .{ .queue = "load" });
    var worker_conn = try sqlite.Connection.open(path, .{});
    defer worker_conn.close();
    const wq = queue.Sql{ .conn = worker_conn.db(), .gpa = gpa, .io = io, .clock = q.clock };
    var worker = try queue.Worker(Jobs).init(wq, null, .{ .name = "load", .queues = &.{.{ .name = "load" }} });
    defer worker.deinit();
    var task = try io.concurrent(work, .{&worker});
    var busy: Latency = undefined;
    try latency(io, client, samples, &busy);
    const pending = try q.pending("load");
    worker.stop();
    try task.await(io);
    try out.print("{{\"bench\":\"http GET with SQLite read, 1 s each\",\"idle_requests\":{d},\"idle_p50_us\":{d},\"idle_p99_us\":{d},\"busy_requests\":{d},\"busy_p50_us\":{d},\"busy_p99_us\":{d},\"jobs_drained_during_busy\":{d}}}\n", .{ idle.requests, idle.p50, idle.p99, busy.requests, busy.p50, busy.p99, 20_000 - pending });
    try out.flush();
}

const Latency = struct { requests: usize, p50: u64, p99: u64 };

fn latency(io: Io, client: bazig.testing.Client, samples: []u64, result: *Latency) !void {
    const begin = Io.Timestamp.now(io, .awake);
    var n: usize = 0;
    while (n < samples.len and begin.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds() < std.time.ns_per_s) : (n += 1) {
        const start = Io.Timestamp.now(io, .awake);
        var res = try client.get("/");
        res.deinit();
        samples[n] = nsPerOp(io, start, 1) / 1000;
    }
    const used = samples[0..n];
    std.mem.sort(u64, used, {}, std.sort.asc(u64));
    result.* = .{ .requests = n, .p50 = used[n / 2], .p99 = used[n * 99 / 100] };
}
