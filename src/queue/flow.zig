const std = @import("std");
const db = @import("bazig_db");
const queue = @import("root.zig");
const Flow = @This();
const Bytes = []const u8;

q: queue.Sql,
pub const Id = [32]u8;
pub const Kind = enum { chain, batch };
pub const Member = struct { id: Id, step: i64 };
pub const Progress = struct { chain: bool, total: i64, completed: i64, failed: i64, canceled: bool };

pub const schema: db.Migration = .{ .id = "0004_bazig_flows", .kind = .{ .schema = .{ .up = up, .down = down } } };
fn up(s: *db.Schema) !void {
    try s.createTable("bazig_flows", &.{
        .string("flow_id", 32, .{ .primary_key = true }), .int("is_chain", .{}), .int("total", .{}),
        .int("completed", .{}),                           .int("failed", .{}),   .int("canceled", .{}),
    });
    try s.addColumn("bazig_jobs", .string("flow_id", 32, .{ .nullable = true }));
    try s.addColumn("bazig_jobs", .int("flow_step", .{ .nullable = true }));
    try s.createIndex("bazig_flow_step", "bazig_jobs", &.{ "flow_id", "flow_step" }, false);
}
fn down(s: *db.Schema) !void {
    try s.dropIndex("bazig_flow_step", "bazig_jobs");
    try s.dropColumn("bazig_jobs", "flow_step");
    try s.dropColumn("bazig_jobs", "flow_id");
    try s.dropTable("bazig_flows");
}

fn text(s: Bytes) db.Value {
    return .{ .text = s };
}
fn num(v: i64) db.Value {
    return .{ .int = v };
}

pub fn start(f: Flow, kind: Kind, name: Bytes, messages: []const queue.Message, callback: ?queue.Message) !Id {
    const q = f.q;
    if (!queue.validName(name) or messages.len == 0 or messages.len > 1000) return error.InvalidFlow;
    var tx = try q.conn.begin();
    defer tx.deinit();
    var random: [16]u8 = undefined;
    try q.io.randomSecure(&random);
    const id = std.fmt.bytesToHex(random, .lower);
    _ = try q.exec("INSERT INTO bazig_flows(flow_id,is_chain,total,completed,failed,canceled) VALUES (?,?,?,0,0,0)", &.{ text(&id), num(@intFromBool(kind == .chain)), num(@intCast(messages.len)) });
    const now = q.clock.wallMs();
    for (messages, 0..) |msg, i| try f.enqueue(id, @intCast(i), name, msg, now, kind == .chain and i != 0);
    if (callback) |msg| try f.enqueue(id, @intCast(messages.len), name, msg, now, true);
    try tx.commit();
    return id;
}

fn enqueue(f: Flow, id: Id, index: i64, name: Bytes, msg: queue.Message, now: i64, blocked: bool) !void {
    if (!queue.validName(msg.id) or msg.version == 0 or msg.bytes.len > @min(65535, f.q.max_payload_bytes)) return error.InvalidJob;
    var random: [16]u8 = undefined;
    try f.q.io.randomSecure(&random);
    const owner = std.fmt.bytesToHex(random, .lower);
    _ = try f.q.exec("INSERT INTO bazig_jobs(queue_name,job_type,job_version,payload,created_ms,ready_ms,attempts,max_attempts,lease_token,lease_until,flow_id,flow_step) VALUES (?,?,?,?,?,?,0,3,?,0,?,?)", &.{ text(name), text(msg.id), num(msg.version), .{ .blob = msg.bytes }, num(now), num(if (blocked) std.math.maxInt(i64) else now), text(&owner), text(&id), num(index) });
}

pub fn progress(f: Flow, id: Id) !Progress {
    var rows = try f.q.conn.query(f.q.statement("SELECT is_chain,total,completed,failed,canceled FROM bazig_flows WHERE flow_id=?"), &.{text(&id)});
    defer rows.deinit();
    if (!try rows.next()) return error.UnknownFlow;
    return .{ .chain = try rows.int(0) != 0, .total = try rows.int(1), .completed = try rows.int(2), .failed = try rows.int(3), .canceled = try rows.int(4) != 0 };
}

pub fn cancel(f: Flow, id: Id) !void {
    var tx = try f.q.conn.begin();
    defer tx.deinit();
    _ = try f.q.exec("UPDATE bazig_flows SET canceled=1 WHERE flow_id=? AND completed+failed<total", &.{text(&id)});
    if ((try f.progress(id)).canceled) try f.clearPending(id);
    try tx.commit();
}
fn clearPending(f: Flow, id: Id) !void {
    _ = try f.q.exec("DELETE FROM bazig_jobs WHERE flow_id=? AND failed_ms IS NULL AND lease_until<=?", &.{ text(&id), num(f.q.clock.wallMs()) });
}

pub fn complete(f: Flow, member: Member, success: bool) !void {
    const q = f.q;
    if (!q.conn.inTransaction()) return error.TransactionRequired;
    const id = member.id;
    _ = try q.exec("UPDATE bazig_flows SET completed=completed+?,failed=failed+? WHERE flow_id=?", &.{ num(@intFromBool(success)), num(@intFromBool(!success)), text(&id) });
    const p = try f.progress(id);
    if (!success) _ = try q.exec("UPDATE bazig_jobs SET flow_id=NULL,flow_step=NULL WHERE flow_id=? AND flow_step=?", &.{ text(&id), num(member.step) });
    if (p.canceled or (p.chain and !success)) return f.clearPending(id);
    if (p.completed + p.failed == p.total) {
        _ = try q.exec("UPDATE bazig_jobs SET ready_ms=?,flow_id=NULL,flow_step=NULL WHERE flow_id=? AND flow_step=?", &.{ num(q.clock.wallMs()), text(&id), num(p.total) });
    } else if (p.chain) {
        _ = try q.exec("UPDATE bazig_jobs SET ready_ms=? WHERE flow_id=? AND flow_step=?", &.{ num(q.clock.wallMs()), text(&id), num(member.step + 1) });
    }
}
