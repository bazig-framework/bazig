//! A `Connection` owns a single heap-pinned network state so it can move freely into a `Pool`. Use
//! from one thread at a time. Column slices returned from `Rows` are borrowed until the next
//! `next()` or `deinit()`.
const std = @import("std");
const Io = std.Io;
const bazig = @import("bazig");
const bazig_db = @import("bazig_db");

pub const auth = @import("auth.zig");
pub const SslMode = bazig_db.SslMode;

const default_max_packet_bytes: usize = 64 * 1024 * 1024;
const max_single_packet: usize = 0xffffff;

const cap_long_password: u32 = 0x0000_0001;
const cap_long_flag: u32 = 0x0000_0004;
const cap_connect_with_db: u32 = 0x0000_0008;
const cap_protocol_41: u32 = 0x0000_0200;
const cap_ssl: u32 = 0x0000_0800;
const cap_transactions: u32 = 0x0000_2000;
const cap_secure_connection: u32 = 0x0000_8000;
const cap_multi_statements: u32 = 0x0001_0000;
const cap_multi_results: u32 = 0x0002_0000;
const cap_plugin_auth: u32 = 0x0008_0000;

const status_in_trans: u16 = 0x0001;
const status_more_results: u16 = 0x0008;

const flag_unsigned: u16 = 0x0020;

const com_quit: u8 = 0x01;
const com_query: u8 = 0x03;
const com_stmt_prepare: u8 = 0x16;
const com_stmt_execute: u8 = 0x17;
const com_stmt_close: u8 = 0x19;

const header_ok: u8 = 0x00;
const header_auth_more_data: u8 = 0x01;
const header_eof: u8 = 0xfe;
const header_auth_switch: u8 = 0xfe;
const header_err: u8 = 0xff;

const sha2_request_public_key: u8 = 0x02;
const sha2_fast_auth_success: u8 = 0x03;
const sha2_full_auth: u8 = 0x04;

const type_tiny: u8 = 0x01;
const type_short: u8 = 0x02;
const type_long: u8 = 0x03;
const type_float: u8 = 0x04;
const type_double: u8 = 0x05;
const type_null: u8 = 0x06;
const type_longlong: u8 = 0x08;
const type_int24: u8 = 0x09;
const type_year: u8 = 0x0d;
const type_blob: u8 = 0xfc;
const type_var_string: u8 = 0xfd;

const er_unknown_stmt_handler: u16 = 1243;
const er_need_reprepare: u16 = 1615;

const handshake_v10: u8 = 10;
const charset_utf8mb4_general_ci: u8 = 45;

const GreetingAfterVersion = extern struct {
    connection_id: [4]u8,
    salt: [8]u8,
    filler: u8,
    capabilities_low: [2]u8,
    charset: u8,
    status: [2]u8,
    capabilities_high: [2]u8,
    auth_data_len: u8,
    reserved: [10]u8,
};

const ColumnAfterNames = extern struct {
    fixed_len: u8,
    charset: [2]u8,
    display_len: [4]u8,
    field_type: u8,
    flags: [2]u8,
};

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 3306,
    user: []const u8 = "root",
    password: []const u8 = "",
    database: []const u8 = "",
    sslmode: SslMode = .require,
    /// Off by default: an attacker on the path could read the password through unverified TLS or
    /// replace the server's RSA key.
    allow_insecure_auth: bool = false,
    connect_timeout_ms: u32 = 5000,
    max_packet_bytes: usize = default_max_packet_bytes,

    /// Caller owns the returned string slices and releases them with `deinit(gpa)`.
    pub fn parseUrl(gpa: std.mem.Allocator, url: []const u8) !Config {
        const uri = try std.Uri.parse(url);
        if (!std.mem.eql(u8, uri.scheme, "mysql") and !std.mem.eql(u8, uri.scheme, "mariadb"))
            return error.InvalidUrl;
        const host = if (uri.host) |h| try decodeComponent(gpa, h) else return error.InvalidUrl;
        errdefer gpa.free(host);
        const user = if (uri.user) |u| try decodeComponent(gpa, u) else try gpa.dupe(u8, "root");
        errdefer gpa.free(user);
        const password = if (uri.password) |p| try decodeComponent(gpa, p) else try gpa.dupe(u8, "");
        errdefer gpa.free(password);
        const path_decoded = try decodeComponent(gpa, uri.path);
        defer gpa.free(path_decoded);
        const database = try gpa.dupe(u8, std.mem.trimStart(u8, path_decoded, "/"));
        errdefer gpa.free(database);

        var sslmode: SslMode = .require;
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
            .port = uri.port orelse 3306,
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
            .max_packet_bytes = cfg.max_packet_bytes,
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
        .percent_encoded => |s| blk: {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            var i: usize = 0;
            while (i < s.len) {
                if (s[i] == '%' and i + 2 < s.len) {
                    const hi = std.fmt.charToDigit(s[i + 1], 16) catch return error.InvalidUrl;
                    const lo = std.fmt.charToDigit(s[i + 2], 16) catch return error.InvalidUrl;
                    try out.append(gpa, (hi << 4) | lo);
                    i += 3;
                } else {
                    try out.append(gpa, s[i]);
                    i += 1;
                }
            }
            break :blk out.toOwnedSlice(gpa);
        },
    };
}

const ColumnMeta = struct {
    name_start: usize,
    name_len: usize,
    field_type: u8,
    flags: u16,
};

const max_cached_stmts = 32;
const CachedStmt = struct {
    sql: []u8,
    stmt_id: u32,
    num_params: u16,
    last_used: u64,
};

const Cell = union(enum) {
    null,
    int: i64,
    real: f64,
    bytes: struct { start: usize, len: usize },
};

const Results = bazig_db.BufferedRows(State, ColumnMeta, Cell);

const State = struct {
    gpa: std.mem.Allocator,
    io: Io,
    transport: *bazig_db.Transport,
    max_packet_bytes: usize,
    metrics: ?*bazig.metrics.Registry = null,
    faults: ?*bazig.testing.Faults = null,
    status_flags: u16 = 0,
    last_changes: usize = 0,
    last_insert_id: i64 = 0,
    broken: bool = false,
    pkt_buf: std.ArrayList(u8) = .empty,
    cmd_buf: std.ArrayList(u8) = .empty,
    err_buf: std.ArrayList(u8) = .empty,
    columns: std.ArrayList(ColumnMeta) = .empty,
    col_names: std.ArrayList(u8) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    row_data: std.ArrayList(u8) = .empty,
    stmt_cache: [max_cached_stmts]?CachedStmt = @splat(null),
    stmt_tick: u64 = 0,
    row_count: usize = 0,
    results: Results = .{},

    fn clearResults(s: *State) void {
        s.col_names.clearRetainingCapacity();
        s.columns.clearRetainingCapacity();
        s.cells.clearRetainingCapacity();
        s.row_data.clearRetainingCapacity();
        s.row_count = 0;
        s.results.active = null;
    }

    fn closeStmt(s: *State, stmt_id: u32) void {
        if (s.broken) return;
        var close_pkt: [5]u8 = undefined;
        close_pkt[0] = com_stmt_close;
        std.mem.writeInt(u32, close_pkt[1..5], stmt_id, .little);
        var cseq: u8 = 0;
        s.writePacket(&cseq, &close_pkt) catch {};
    }

    fn clearStmtCache(s: *State, send_close: bool) void {
        for (&s.stmt_cache) |*slot| {
            if (slot.*) |entry| {
                if (send_close) s.closeStmt(entry.stmt_id);
                s.gpa.free(entry.sql);
                slot.* = null;
            }
        }
    }

    fn findCachedStmt(s: *State, sql: []const u8) ?usize {
        for (&s.stmt_cache, 0..) |*slot, i| {
            if (slot.*) |*entry| if (std.mem.eql(u8, entry.sql, sql)) {
                s.stmt_tick +%= 1;
                entry.last_used = s.stmt_tick;
                return i;
            };
        }
        return null;
    }

    fn cacheStmt(s: *State, sql: []const u8, stmt_id: u32, num_params: u16) ?usize {
        const owned = s.gpa.dupe(u8, sql) catch return null;
        var target: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        for (s.stmt_cache, 0..) |slot, i| {
            if (slot == null) {
                target = i;
                break;
            }
            if (slot.?.last_used < oldest) {
                oldest = slot.?.last_used;
                target = i;
            }
        }
        if (s.stmt_cache[target]) |evicted| {
            s.closeStmt(evicted.stmt_id);
            s.gpa.free(evicted.sql);
        }
        s.stmt_tick +%= 1;
        s.stmt_cache[target] = .{ .sql = owned, .stmt_id = stmt_id, .num_params = num_params, .last_used = s.stmt_tick };
        return target;
    }

    fn deinit(s: *State) void {
        s.clearStmtCache(false);
        s.results.reset();
        s.columns.deinit(s.gpa);
        s.col_names.deinit(s.gpa);
        s.cells.deinit(s.gpa);
        s.row_data.deinit(s.gpa);
        s.pkt_buf.deinit(s.gpa);
        s.cmd_buf.deinit(s.gpa);
        s.err_buf.deinit(s.gpa);
        s.transport.close(s.gpa, s.io);
        s.gpa.destroy(s);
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

    fn writePacket(s: *State, seq: *u8, payload: []const u8) bazig_db.Error!void {
        const out = s.transport.writer();
        var offset: usize = 0;
        while (true) {
            const chunk_len = @min(payload.len - offset, max_single_packet);
            const hdr = [4]u8{
                @intCast(chunk_len & 0xff),
                @intCast((chunk_len >> 8) & 0xff),
                @intCast((chunk_len >> 16) & 0xff),
                seq.*,
            };
            seq.* +%= 1;
            out.writeAll(&hdr) catch |err| return s.ioFail(err);
            out.writeAll(payload[offset .. offset + chunk_len]) catch |err| return s.ioFail(err);
            offset += chunk_len;
            if (chunk_len < max_single_packet) break;
        }
        s.transport.flush() catch |err| return s.ioFail(err);
    }

    fn readPacket(s: *State, seq_out: ?*u8) bazig_db.Error![]const u8 {
        const r = s.transport.reader();
        s.pkt_buf.clearRetainingCapacity();
        while (true) {
            var hdr: [4]u8 = undefined;
            r.readSliceAll(&hdr) catch |err| return s.ioFail(err);
            const len: usize = @as(usize, hdr[0]) | (@as(usize, hdr[1]) << 8) | (@as(usize, hdr[2]) << 16);
            if (seq_out) |p| p.* = hdr[3] +% 1;
            if (s.pkt_buf.items.len + len > s.max_packet_bytes) return s.protoFail();
            const start = s.pkt_buf.items.len;
            s.pkt_buf.resize(s.gpa, start + len) catch return error.OutOfMemory;
            r.readSliceAll(s.pkt_buf.items[start .. start + len]) catch |err| return s.ioFail(err);
            if (len < max_single_packet) break;
        }
        return s.pkt_buf.items;
    }

    fn parseErr(s: *State, pkt: []const u8) bazig_db.Error {
        if (pkt.len < 3) return s.protoFail();
        const code = std.mem.readInt(u16, pkt[1..3], .little);
        var msg_start: usize = 3;
        if (pkt.len >= 9 and pkt[3] == '#') msg_start = 9;
        s.err_buf.clearRetainingCapacity();
        s.err_buf.appendSlice(s.gpa, pkt[msg_start..]) catch {};
        return switch (code) {
            1062, 1451, 1452, 1048, 3819 => error.Constraint,
            1205, 1213 => error.Busy,
            1045, 1044 => error.AuthFailed,
            else => error.Driver,
        };
    }

    fn parseOk(s: *State, pkt: []const u8) bazig_db.Error!void {
        if (pkt.len < 5) return s.protoFail();
        var pos: usize = 1;
        const affected = readLenEncInt(pkt, &pos) orelse return s.protoFail();
        const insert_id = readLenEncInt(pkt, &pos) orelse return s.protoFail();
        if (pos + 2 > pkt.len) return s.protoFail();
        s.status_flags = std.mem.readInt(u16, pkt[pos..][0..2], .little);
        s.last_changes = @intCast(affected);
        s.last_insert_id = @intCast(insert_id);
    }

    fn handshake(s: *State, cfg: Config) !void {
        var seq: u8 = 0;
        const init_pkt = try s.readPacket(&seq);
        if (init_pkt.len < 15 or init_pkt[0] == header_err) {
            if (init_pkt.len >= 3 and init_pkt[0] == header_err) return s.parseErr(init_pkt);
            return s.protoFail();
        }
        if (init_pkt[0] != handshake_v10) return s.protoFail();
        const ver_end = std.mem.findScalarPos(u8, init_pkt, 1, 0) orelse return s.protoFail();
        var pos = ver_end + 1;
        if (pos + @sizeOf(GreetingAfterVersion) > init_pkt.len) return s.protoFail();
        const greeting: *const GreetingAfterVersion = @ptrCast(init_pkt[pos..][0..@sizeOf(GreetingAfterVersion)]);
        pos += @sizeOf(GreetingAfterVersion);
        s.status_flags = std.mem.readInt(u16, &greeting.status, .little);
        const server_caps = std.mem.readInt(u32, &(greeting.capabilities_low ++ greeting.capabilities_high), .little);
        const auth_data_len = greeting.auth_data_len;
        var salt_buf: [32]u8 = undefined;
        salt_buf[0..8].* = greeting.salt;
        var salt_len: usize = 8;
        if ((server_caps & cap_secure_connection) != 0) {
            const part2_len = @max(@as(usize, 13), if (auth_data_len > 8) @as(usize, auth_data_len) - 8 else 0);
            if (pos + part2_len > init_pkt.len) return s.protoFail();
            const take = @min(part2_len, salt_buf.len - 8);
            @memcpy(salt_buf[8 .. 8 + take], init_pkt[pos .. pos + take]);
            salt_len = 8 + take;
            if (salt_len > 0 and salt_buf[salt_len - 1] == 0) salt_len -= 1;
            pos += part2_len;
        }
        var plugin_buf: [64]u8 = undefined;
        var plugin_name: []const u8 = "mysql_native_password";
        if ((server_caps & cap_plugin_auth) != 0 and pos < init_pkt.len) {
            const pend = std.mem.findScalarPos(u8, init_pkt, pos, 0) orelse init_pkt.len;
            const pname = init_pkt[pos..pend];
            const copy_len = @min(pname.len, plugin_buf.len);
            @memcpy(plugin_buf[0..copy_len], pname[0..copy_len]);
            plugin_name = plugin_buf[0..copy_len];
        }

        var caps: u32 = cap_long_password | cap_long_flag | cap_protocol_41 | cap_transactions |
            cap_secure_connection | cap_multi_statements | cap_multi_results | cap_plugin_auth;
        if (cfg.database.len > 0) caps |= cap_connect_with_db;
        if (cfg.sslmode != .disable) {
            if ((server_caps & cap_ssl) == 0) return error.AuthFailed;
            caps |= cap_ssl;
            var ssl_req: [32]u8 = @splat(0);
            std.mem.writeInt(u32, ssl_req[0..4], caps, .little);
            std.mem.writeInt(u32, ssl_req[4..8], @intCast(@min(cfg.max_packet_bytes, max_single_packet)), .little);
            ssl_req[8] = charset_utf8mb4_general_ci;
            try s.writePacket(&seq, &ssl_req);
            try s.transport.upgradeTls(s.gpa, s.io, cfg.host, cfg.sslmode);
        }

        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(s.gpa);
        var fixed: [32]u8 = @splat(0);
        std.mem.writeInt(u32, fixed[0..4], caps, .little);
        std.mem.writeInt(u32, fixed[4..8], @intCast(@min(cfg.max_packet_bytes, max_single_packet)), .little);
        fixed[8] = charset_utf8mb4_general_ci;
        try resp.appendSlice(s.gpa, &fixed);
        try resp.appendSlice(s.gpa, cfg.user);
        try resp.append(s.gpa, 0);

        var auth_buf: [32]u8 = undefined;
        const auth_resp = computeAuthResponse(plugin_name, cfg.password, salt_buf[0..salt_len], &auth_buf);
        try resp.append(s.gpa, @intCast(auth_resp.len));
        try resp.appendSlice(s.gpa, auth_resp);
        if (cfg.database.len > 0) {
            try resp.appendSlice(s.gpa, cfg.database);
            try resp.append(s.gpa, 0);
        }
        try resp.appendSlice(s.gpa, plugin_name);
        try resp.append(s.gpa, 0);
        try s.writePacket(&seq, resp.items);

        while (true) {
            const pkt = try s.readPacket(&seq);
            if (pkt.len == 0) return s.protoFail();
            switch (pkt[0]) {
                header_ok => return s.parseOk(pkt),
                header_err => return s.parseErr(pkt),
                header_auth_more_data => {
                    if (pkt.len < 2) return s.protoFail();
                    if (pkt[1] == sha2_fast_auth_success) {
                        continue;
                    } else if (pkt[1] == sha2_full_auth) {
                        if (!bazig_db.mayRevealPassword(cfg.host, cfg.sslmode, cfg.allow_insecure_auth)) return error.InsecureAuth;
                        if (s.transport.tls_client != null) {
                            var pwd_pkt: std.ArrayList(u8) = .empty;
                            defer pwd_pkt.deinit(s.gpa);
                            try pwd_pkt.appendSlice(s.gpa, cfg.password);
                            try pwd_pkt.append(s.gpa, 0);
                            try s.writePacket(&seq, pwd_pkt.items);
                        } else {
                            try s.writePacket(&seq, &.{sha2_request_public_key});
                            const key_pkt = try s.readPacket(&seq);
                            if (key_pkt.len < 2 or key_pkt[0] != header_auth_more_data) return error.AuthFailed;
                            var enc_buf: [512]u8 = undefined;
                            const encrypted = try auth.encryptPasswordPem(s.io, key_pkt[1..], cfg.password, salt_buf[0..salt_len], &enc_buf);
                            try s.writePacket(&seq, encrypted);
                        }
                    } else return error.AuthFailed;
                },
                header_auth_switch => {
                    const end = std.mem.findScalarPos(u8, pkt, 1, 0) orelse return s.protoFail();
                    const new_plugin = pkt[1..end];
                    var new_salt = if (end + 1 < pkt.len) pkt[end + 1 ..] else "";
                    if (new_salt.len > 0 and new_salt[new_salt.len - 1] == 0) new_salt = new_salt[0 .. new_salt.len - 1];
                    const switch_resp = computeAuthResponse(new_plugin, cfg.password, new_salt, &auth_buf);
                    try s.writePacket(&seq, switch_resp);
                },
                else => return s.protoFail(),
            }
        }
    }

    fn prepareStmt(s: *State, sql: []const u8) bazig_db.Error!struct { stmt_id: u32, num_params: u16 } {
        s.cmd_buf.clearRetainingCapacity();
        s.cmd_buf.append(s.gpa, com_stmt_prepare) catch return error.OutOfMemory;
        s.cmd_buf.appendSlice(s.gpa, sql) catch return error.OutOfMemory;
        var seq: u8 = 0;
        try s.writePacket(&seq, s.cmd_buf.items);

        const prep_pkt = try s.readPacket(null);
        if (prep_pkt.len == 0) return s.protoFail();
        if (prep_pkt[0] == header_err) return s.parseErr(prep_pkt);
        if (prep_pkt[0] != header_ok or prep_pkt.len < 12) return s.protoFail();
        const stmt_id = std.mem.readInt(u32, prep_pkt[1..5], .little);
        const num_cols = std.mem.readInt(u16, prep_pkt[5..7], .little);
        const num_params = std.mem.readInt(u16, prep_pkt[7..9], .little);

        if (num_params > 0) {
            for (0..num_params) |_| _ = try s.readPacket(null);
            _ = try s.readPacket(null);
        }
        if (num_cols > 0) {
            for (0..num_cols) |_| _ = try s.readPacket(null);
            _ = try s.readPacket(null);
        }
        return .{ .stmt_id = stmt_id, .num_params = num_params };
    }

    fn runStatement(s: *State, sql: []const u8, params: []const bazig_db.Value, expect_no_rows: bool) bazig_db.Error!void {
        if (s.broken) return error.ConnectionLost;
        if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
        s.clearResults();
        s.last_changes = 0;
        s.last_insert_id = 0;

        var retried = false;
        while (true) {
            var cached_idx = s.findCachedStmt(sql);
            var uncached_id: ?u32 = null;
            defer if (uncached_id) |id| s.closeStmt(id);

            const stmt_id, const num_params = if (cached_idx) |idx| blk: {
                const entry = s.stmt_cache[idx].?;
                break :blk .{ entry.stmt_id, entry.num_params };
            } else blk: {
                const prepared = try s.prepareStmt(sql);
                cached_idx = s.cacheStmt(sql, prepared.stmt_id, prepared.num_params);
                if (cached_idx == null) uncached_id = prepared.stmt_id;
                break :blk .{ prepared.stmt_id, prepared.num_params };
            };

            if (params.len != num_params) return error.BindingCount;

            const cmd = &s.cmd_buf;
            cmd.clearRetainingCapacity();
            cmd.append(s.gpa, com_stmt_execute) catch return error.OutOfMemory;
            appendIntLe(cmd, s.gpa, u32, stmt_id) catch return error.OutOfMemory;
            const no_cursor: u8 = 0;
            cmd.append(s.gpa, no_cursor) catch return error.OutOfMemory;
            const iterations: u32 = 1;
            appendIntLe(cmd, s.gpa, u32, iterations) catch return error.OutOfMemory;
            if (params.len > 0) {
                const bitmap_len = (params.len + 7) / 8;
                const bm_start = cmd.items.len;
                cmd.appendNTimes(s.gpa, 0, bitmap_len) catch return error.OutOfMemory;
                for (params, 0..) |p, i| {
                    if (p == .null) cmd.items[bm_start + i / 8] |= @as(u8, 1) << @intCast(i % 8);
                }
                const types_follow: u8 = 1;
                cmd.append(s.gpa, types_follow) catch return error.OutOfMemory;
                for (params) |p| {
                    const tcode: u8 = switch (p) {
                        .null => type_null,
                        .bool => type_tiny,
                        .int => type_longlong,
                        .real => type_double,
                        .text => type_var_string,
                        .blob => type_blob,
                    };
                    cmd.appendSlice(s.gpa, &.{ tcode, 0x00 }) catch return error.OutOfMemory;
                }
                for (params) |p| {
                    switch (p) {
                        .null => {},
                        .bool => |v| cmd.append(s.gpa, if (v) 1 else 0) catch return error.OutOfMemory,
                        .int => |v| appendIntLe(cmd, s.gpa, i64, v) catch return error.OutOfMemory,
                        .real => |v| appendIntLe(cmd, s.gpa, u64, @bitCast(v)) catch return error.OutOfMemory,
                        .text, .blob => |bytes| {
                            appendLenEncInt(cmd, s.gpa, bytes.len) catch return error.OutOfMemory;
                            cmd.appendSlice(s.gpa, bytes) catch return error.OutOfMemory;
                        },
                    }
                }
            }
            var seq: u8 = 0;
            try s.writePacket(&seq, cmd.items);

            const first = try s.readPacket(null);
            if (first.len == 0) return s.protoFail();
            if (first[0] == header_err) {
                if (!retried and cached_idx != null and first.len >= 3) {
                    const code = std.mem.readInt(u16, first[1..3], .little);
                    if (code == er_unknown_stmt_handler or code == er_need_reprepare) {
                        const entry = s.stmt_cache[cached_idx.?].?;
                        s.closeStmt(entry.stmt_id);
                        s.gpa.free(entry.sql);
                        s.stmt_cache[cached_idx.?] = null;
                        retried = true;
                        continue;
                    }
                }
                return s.parseErr(first);
            }
            if (first[0] == header_ok) return s.parseOk(first);

            var pos: usize = 0;
            const col_count = readLenEncInt(first, &pos) orelse return s.protoFail();
            for (0..@intCast(col_count)) |_| {
                const def = try s.readPacket(null);
                try s.parseColumnDef(def);
            }
            const eof1 = try s.readPacket(null);
            if (!isEof(eof1)) return s.protoFail();

            var saw_row = false;
            while (true) {
                const pkt = try s.readPacket(null);
                if (pkt.len == 0) return s.protoFail();
                if (pkt[0] == header_err) return s.parseErr(pkt);
                if (isEof(pkt)) {
                    if (pkt.len >= 5) s.status_flags = std.mem.readInt(u16, pkt[3..5], .little);
                    break;
                }
                if (pkt[0] != header_ok) return s.protoFail();
                saw_row = true;
                if (!expect_no_rows) try s.parseBinaryRow(pkt);
            }
            if (expect_no_rows and saw_row) {
                s.clearResults();
                return error.UnexpectedRows;
            }
            return;
        }
    }

    fn runScript(s: *State, sql: []const u8) bazig_db.Error!void {
        if (s.broken) return error.ConnectionLost;
        if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
        s.clearStmtCache(true);
        s.clearResults();
        s.cmd_buf.clearRetainingCapacity();
        s.cmd_buf.append(s.gpa, com_query) catch return error.OutOfMemory;
        s.cmd_buf.appendSlice(s.gpa, sql) catch return error.OutOfMemory;
        var seq: u8 = 0;
        try s.writePacket(&seq, s.cmd_buf.items);

        while (true) {
            const pkt = try s.readPacket(null);
            if (pkt.len == 0) return s.protoFail();
            if (pkt[0] == header_err) return s.parseErr(pkt);
            if (pkt[0] == header_ok) {
                try s.parseOk(pkt);
            } else {
                var pos: usize = 0;
                const ncols = readLenEncInt(pkt, &pos) orelse return s.protoFail();
                for (0..@intCast(ncols)) |_| _ = try s.readPacket(null);
                _ = try s.readPacket(null);
                while (true) {
                    const rp = try s.readPacket(null);
                    if (rp.len == 0) return s.protoFail();
                    if (rp[0] == header_err) return s.parseErr(rp);
                    if (isEof(rp)) {
                        if (rp.len >= 5) s.status_flags = std.mem.readInt(u16, rp[3..5], .little);
                        break;
                    }
                }
            }
            if ((s.status_flags & status_more_results) == 0) break;
        }
    }

    fn parseColumnDef(s: *State, pkt: []const u8) bazig_db.Error!void {
        var pos: usize = 0;
        for (0..4) |_| _ = readLenEncSlice(pkt, &pos) orelse return s.protoFail();
        const name_raw = readLenEncSlice(pkt, &pos) orelse return s.protoFail();
        _ = readLenEncSlice(pkt, &pos) orelse return s.protoFail();
        if (pos + @sizeOf(ColumnAfterNames) > pkt.len) return s.protoFail();
        const column: *const ColumnAfterNames = @ptrCast(pkt[pos..][0..@sizeOf(ColumnAfterNames)]);
        const flags = std.mem.readInt(u16, &column.flags, .little);
        const name_start = s.col_names.items.len;
        s.col_names.appendSlice(s.gpa, name_raw) catch return error.OutOfMemory;
        s.columns.append(s.gpa, .{ .name_start = name_start, .name_len = name_raw.len, .field_type = column.field_type, .flags = flags }) catch return error.OutOfMemory;
    }

    fn parseBinaryRow(s: *State, pkt: []const u8) bazig_db.Error!void {
        const ncols = s.columns.items.len;
        const bm_len = (ncols + 7 + 2) / 8;
        if (1 + bm_len > pkt.len) return s.protoFail();
        const bm = pkt[1 .. 1 + bm_len];
        var pos: usize = 1 + bm_len;
        for (s.columns.items, 0..) |col, i| {
            const bit_pos = i + 2;
            if ((bm[bit_pos / 8] & (@as(u8, 1) << @intCast(bit_pos % 8))) != 0) {
                s.cells.append(s.gpa, .null) catch return error.OutOfMemory;
                continue;
            }
            const unsigned = (col.flags & flag_unsigned) != 0;
            const cell: Cell = switch (col.field_type) {
                type_tiny => blk: {
                    if (pos + 1 > pkt.len) return s.protoFail();
                    const b = pkt[pos];
                    pos += 1;
                    break :blk .{ .int = if (unsigned) @as(i64, b) else @as(i64, @as(i8, @bitCast(b))) };
                },
                type_short, type_year => blk: {
                    if (pos + 2 > pkt.len) return s.protoFail();
                    const v = std.mem.readInt(u16, pkt[pos..][0..2], .little);
                    pos += 2;
                    break :blk .{ .int = if (unsigned) @as(i64, v) else @as(i64, @as(i16, @bitCast(v))) };
                },
                type_long, type_int24 => blk: {
                    if (pos + 4 > pkt.len) return s.protoFail();
                    const v = std.mem.readInt(u32, pkt[pos..][0..4], .little);
                    pos += 4;
                    break :blk .{ .int = if (unsigned) @as(i64, v) else @as(i64, @as(i32, @bitCast(v))) };
                },
                type_longlong => blk: {
                    if (pos + 8 > pkt.len) return s.protoFail();
                    const v = std.mem.readInt(i64, pkt[pos..][0..8], .little);
                    pos += 8;
                    break :blk .{ .int = v };
                },
                type_float => blk: {
                    if (pos + 4 > pkt.len) return s.protoFail();
                    const bits = std.mem.readInt(u32, pkt[pos..][0..4], .little);
                    pos += 4;
                    break :blk .{ .real = @as(f64, @as(f32, @bitCast(bits))) };
                },
                type_double => blk: {
                    if (pos + 8 > pkt.len) return s.protoFail();
                    const bits = std.mem.readInt(u64, pkt[pos..][0..8], .little);
                    pos += 8;
                    break :blk .{ .real = @bitCast(bits) };
                },
                else => blk: {
                    const slice = readLenEncSlice(pkt, &pos) orelse return s.protoFail();
                    const start = s.row_data.items.len;
                    s.row_data.appendSlice(s.gpa, slice) catch return error.OutOfMemory;
                    break :blk .{ .bytes = .{ .start = start, .len = slice.len } };
                },
            };
            s.cells.append(s.gpa, cell) catch return error.OutOfMemory;
        }
        s.row_count += 1;
    }
};

fn computeAuthResponse(plugin: []const u8, password: []const u8, salt: []const u8, out: *[32]u8) []const u8 {
    if (password.len == 0) return "";
    if (std.mem.eql(u8, plugin, "caching_sha2_password")) {
        out.* = auth.cachingSha2Scramble(password, salt);
        return out[0..32];
    }
    const native = auth.nativePasswordScramble(password, salt);
    @memcpy(out[0..20], &native);
    return out[0..20];
}

fn isEof(pkt: []const u8) bool {
    return pkt.len > 0 and pkt[0] == header_eof and pkt.len < 9;
}

fn appendIntLe(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime T: type, val: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, val, .little);
    try buf.appendSlice(gpa, &bytes);
}

fn appendLenEncInt(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, val: u64) !void {
    if (val < 251) {
        try buf.append(gpa, @intCast(val));
    } else if (val < (1 << 16)) {
        try buf.append(gpa, 0xfc);
        try appendIntLe(buf, gpa, u16, @intCast(val));
    } else if (val < (1 << 24)) {
        try buf.append(gpa, 0xfd);
        try buf.appendSlice(gpa, &.{ @intCast(val & 0xff), @intCast((val >> 8) & 0xff), @intCast((val >> 16) & 0xff) });
    } else {
        try buf.append(gpa, 0xfe);
        try appendIntLe(buf, gpa, u64, val);
    }
}

fn readLenEncInt(pkt: []const u8, pos: *usize) ?u64 {
    if (pos.* >= pkt.len) return null;
    const first = pkt[pos.*];
    pos.* += 1;
    if (first < 0xfb) return first;
    if (first == 0xfc) {
        if (pos.* + 2 > pkt.len) return null;
        const v = std.mem.readInt(u16, pkt[pos.*..][0..2], .little);
        pos.* += 2;
        return v;
    }
    if (first == 0xfd) {
        if (pos.* + 3 > pkt.len) return null;
        const v: u64 = @as(u64, pkt[pos.*]) | (@as(u64, pkt[pos.* + 1]) << 8) | (@as(u64, pkt[pos.* + 2]) << 16);
        pos.* += 3;
        return v;
    }
    if (first == 0xfe) {
        if (pos.* + 8 > pkt.len) return null;
        const v = std.mem.readInt(u64, pkt[pos.*..][0..8], .little);
        pos.* += 8;
        return v;
    }
    return null;
}

fn readLenEncSlice(pkt: []const u8, pos: *usize) ?[]const u8 {
    const len_u64 = readLenEncInt(pkt, pos) orelse return null;
    const len = std.math.cast(usize, len_u64) orelse return null;
    if (pos.* + len > pkt.len) return null;
    const slice = pkt[pos.* .. pos.* + len];
    pos.* += len;
    return slice;
}

/// Owns one MySQL/MariaDB connection handle. Use from one thread at a time and close once.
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
                .max_packet_bytes = config.max_packet_bytes,
            };
            break :blk s;
        };
        errdefer state.deinit();
        try state.handshake(config);
        return .{ .state = state };
    }

    pub fn close(conn: *Connection) void {
        if (!conn.state.broken) {
            var seq: u8 = 0;
            conn.state.writePacket(&seq, &.{com_quit}) catch {};
        }
        conn.state.deinit();
        conn.* = undefined;
    }

    pub fn db(conn: Connection) bazig_db.Conn {
        return .{ .ptr = conn.state, .dialect = .mysql, .vtable = &db_vtable, .metrics = conn.state.metrics, .faults = conn.state.faults };
    }

    pub fn inTransaction(conn: Connection) bool {
        return (conn.state.status_flags & status_in_trans) != 0;
    }

    pub fn changes(conn: Connection) usize {
        return conn.state.last_changes;
    }

    pub fn lastInsertRowId(conn: Connection) i64 {
        return conn.state.last_insert_id;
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
            conn.state.runScript("ROLLBACK") catch return false;
        }
        conn.state.results.reset();
        conn.state.clearResults();
        return !conn.state.broken;
    }

    pub fn deinitConfig(gpa: std.mem.Allocator, cfg: *@This().Config) void {
        cfg.deinit(gpa);
    }
};

/// Thread-safe bounded MySQL/MariaDB connection pool. Copies `config` strings internally.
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
            return (try Results.currentCell(r, index)) == .null;
        }
    }.f,
    .boolean = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error!bool {
            return switch (try Results.currentCell(r, index)) {
                .int => |v| v != 0,
                else => error.ColumnType,
            };
        }
    }.f,
    .int = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error!i64 {
            const s = Results.owner(r);
            return switch (try Results.currentCell(r, index)) {
                .int => |v| v,
                .bytes => |b| std.fmt.parseInt(i64, s.row_data.items[b.start .. b.start + b.len], 10) catch error.ColumnType,
                else => error.ColumnType,
            };
        }
    }.f,
    .real = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error!f64 {
            const s = Results.owner(r);
            return switch (try Results.currentCell(r, index)) {
                .real => |v| v,
                .int => |v| @floatFromInt(v),
                .bytes => |b| std.fmt.parseFloat(f64, s.row_data.items[b.start .. b.start + b.len]) catch error.ColumnType,
                else => error.ColumnType,
            };
        }
    }.f,
    .text = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error![]const u8 {
            const s = Results.owner(r);
            return switch (try Results.currentCell(r, index)) {
                .bytes => |b| s.row_data.items[b.start .. b.start + b.len],
                else => error.ColumnType,
            };
        }
    }.f,
    .blob = struct {
        fn f(r: *const bazig_db.Rows, index: usize) bazig_db.Error![]const u8 {
            const s = Results.owner(r);
            return switch (try Results.currentCell(r, index)) {
                .bytes => |b| s.row_data.items[b.start .. b.start + b.len],
                else => error.ColumnType,
            };
        }
    }.f,
};

const db_vtable: bazig_db.Conn.VTable = .{
    .query = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const bazig_db.Value) bazig_db.Error!bazig_db.Rows {
            const s: *State = @ptrCast(@alignCast(ptr));
            return Results.query(s, sql, params, State.runStatement, &rows_vtable);
        }
    }.f,
    .exec = struct {
        fn f(ptr: *anyopaque, sql: []const u8, params: []const bazig_db.Value) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            try s.runStatement(sql, params, true);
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
            if ((s.status_flags & status_in_trans) != 0) return error.AlreadyInTransaction;
            try s.runScript("BEGIN");
        }
    }.f,
    .commit = struct {
        fn f(ptr: *anyopaque) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            try s.runScript("COMMIT");
        }
    }.f,
    .rollback = struct {
        fn f(ptr: *anyopaque) bazig_db.Error!void {
            const s: *State = @ptrCast(@alignCast(ptr));
            if ((s.status_flags & status_in_trans) != 0) try s.runScript("ROLLBACK");
        }
    }.f,
    .inTransaction = struct {
        fn f(ptr: *anyopaque) bool {
            const s: *const State = @ptrCast(@alignCast(ptr));
            return (s.status_flags & status_in_trans) != 0;
        }
    }.f,
    .changes = struct {
        fn f(ptr: *anyopaque) usize {
            const s: *const State = @ptrCast(@alignCast(ptr));
            return s.last_changes;
        }
    }.f,
    .lastInsertRowId = struct {
        fn f(ptr: *anyopaque) i64 {
            const s: *const State = @ptrCast(@alignCast(ptr));
            return s.last_insert_id;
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
