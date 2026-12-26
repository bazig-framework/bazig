//! Returned credentials own their bytes.
const std = @import("std");
const b = @import("bazig");
const db = @import("bazig_db");
const notify = @import("notify.zig");
pub const schema = @import("schema.zig").schema;
pub const schema_v2 = @import("schema.zig").schema_v2;
pub const rbac = @import("rbac.zig");
pub const Notifier = notify.Notifier;
pub const Purpose = notify.Purpose;
pub const Message = notify.Message;
pub const FakeNotifier = notify.FakeNotifier;
pub const LogNotifier = notify.LogNotifier;
pub const RateLimiter = @import("limiter.zig").RateLimiter;
const argon = std.crypto.pwhash.argon2;
const dummy_hash = "$argon2id$v=19$m=19456,t=2,p=1$kn3Ll7ONG2TSDPwumCyC/FSWeJYDaJnTYVjcx6d98vM$0ncZl20qxU46qiff+NKzshvjQTh7jpadYLks0PMtd4k";
const Code = [64]u8;
const Str = []const u8;
pub const lifetime = 7200;
pub const persistent = 30 * 86400;
/// Minimum elapsed seconds before `Browser.current` renews a remembered session and re-emits its cookie.
pub const renew_interval = 86400;

fn random(io: std.Io) !Code {
    var bytes: [32]u8 = undefined;
    try io.randomSecure(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}
fn digest(value: Str) Code {
    var bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &bytes, .{});
    return std.fmt.bytesToHex(bytes, .lower);
}
fn equal(code: Code, input: Str) bool {
    return input.len == 64 and std.crypto.timing_safe.eql(Code, code, input[0..64].*);
}

fn pg(comptime template: Str) Str {
    comptime {
        var rest = template;
        var result: Str = "";
        var n: usize = 1;
        while (std.mem.findScalar(u8, rest, '?')) |i| {
            result = result ++ rest[0..i] ++ std.fmt.comptimePrint("${d}", .{n});
            rest = rest[i + 1 ..];
            n += 1;
        }
        return result ++ rest;
    }
}

pub const Session = struct {
    key: Code,
    csrf: Code,
    user_id: ?i64,
    remember: bool,
    expires_at: i64 = 0,
    stateless: bool = false,
    pub fn matches(self: Session, value: Str) bool {
        return equal(self.csrf, value);
    }
};
pub const SessionInfo = struct {
    id: i64,
    expires_at: i64,
    remember: bool,
    current: bool,
};
pub const Registered = struct {
    id: i64,
    message: Message,
};
pub const Issued = struct { token: Code, session: Session };
pub const Credential = struct {
    id: i64,
    bytes: [90]u8 = undefined,
    len: usize,
    pub fn value(self: *const Credential) Str {
        return self.bytes[0..self.len];
    }
};
pub const Access = struct {
    id: i64,
    user_id: i64,
    scopes: [512]u8 = undefined,
    len: ?usize = null,
    pub fn can(self: *const Access, scope: Str) bool {
        var it = std.mem.tokenizeScalar(u8, self.scopes[0 .. self.len orelse return true], ' ');
        while (it.next()) |name| if (std.mem.eql(u8, name, scope)) return true;
        return false;
    }
};

fn normalize(email: Str, buf: *[254]u8) !Str {
    if (email.len > buf.len) return error.InvalidEmail;
    const at = std.mem.findScalar(u8, email, '@') orelse return error.InvalidEmail;
    if (at == 0 or at + 1 == email.len or std.mem.lastIndexOfScalar(u8, email, '@').? != at) return error.InvalidEmail;
    for (email) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "@.+_-", c) == null) return error.InvalidEmail;
    return std.ascii.lowerString(buf, email);
}

/// One exclusively borrowed connection per operation. gpa backs the Argon2id workspace.
pub const Store = struct {
    conn: db.Conn,
    io: std.Io,
    gpa: std.mem.Allocator,
    notifier: Notifier,
    recovery_floor: std.Io.Duration = .fromSeconds(2),

    fn sql(self: Store, comptime template: Str) Str {
        return if (self.conn.dialect == .postgres) comptime pg(template) else template;
    }
    fn exec(self: Store, comptime template: Str, args: []const db.Value) !void {
        try self.conn.exec(self.sql(template), args);
    }
    fn query(self: Store, comptime template: Str, args: []const db.Value) !db.Rows {
        return self.conn.query(self.sql(template), args);
    }
    fn hash(self: Store, password: Str, buf: *[256]u8) !Str {
        if (password.len < 12 or password.len > 256) return error.InvalidPassword;
        return argon.strHash(password, .{ .allocator = self.gpa, .params = .owasp_2id }, buf, self.io);
    }

    /// Insert the user and verification token inside the caller's open transaction.
    /// Commit the transaction, then deliver `result.message` through `notifier.send`.
    pub fn registerInTx(self: Store, name: Str, email: Str, password: Str, now: i64) !Registered {
        if (name.len < 3 or name.len > 40) return error.InvalidName;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidName;
        var buf: [254]u8 = undefined;
        const address = try normalize(email, &buf);
        var encoded: [256]u8 = undefined;
        const hashed = try self.hash(password, &encoded);
        var username: [40]u8 = undefined;
        const User = struct {
            id: i64 = 0,
            username: Str,
            email: Str,
            password_hash: Str,
            pub const table = "users";
        };
        const uid = try db.insert(User, self.conn, .{ .username = std.ascii.lowerString(&username, name), .email = address, .password_hash = hashed });
        const msg = try self.prepare(uid, address, .verify_email, now);
        return .{ .id = uid, .message = msg };
    }

    pub fn register(self: Store, name: Str, email: Str, password: Str, now: i64) !i64 {
        var tx = try self.conn.begin();
        defer tx.deinit();
        const reg = try self.registerInTx(name, email, password, now);
        try tx.commit();
        try self.notifier.send(reg.message);
        return reg.id;
    }
    pub fn authenticate(self: Store, email: Str, password: Str) !i64 {
        if (password.len > 256) return error.InvalidCredentials;
        var buf: [254]u8 = undefined;
        const addr = normalize(email, &buf) catch "";
        var rows = try self.query("SELECT id,password_hash FROM users WHERE email=?", &.{.{ .text = addr }});
        defer rows.deinit();
        const found = try rows.next();
        argon.strVerify(if (found) try rows.text(1) else dummy_hash, password, .{ .allocator = self.gpa }, self.io) catch |err| switch (err) {
            error.PasswordVerificationFailed => return error.InvalidCredentials,
            else => return err,
        };
        if (!found) return error.InvalidCredentials;
        return rows.int(0);
    }
    pub fn isEmailVerified(self: Store, uid: i64) !bool {
        var rows = try self.query("SELECT id FROM users WHERE id=? AND email_verified_at IS NOT NULL", &.{.{ .int = uid }});
        defer rows.deinit();
        return rows.next();
    }
    fn prepare(self: Store, uid: i64, address: Str, purpose: notify.Purpose, now: i64) !Message {
        var msg = Message{ .purpose = purpose, .token = try random(self.io), .len = address.len };
        @memcpy(msg.address[0..address.len], address);
        const kind = db.Value{ .text = @tagName(purpose) };
        try self.exec("DELETE FROM auth_tokens WHERE user_id=? AND purpose=?", &.{ .{ .int = uid }, kind });
        const ttl: i64 = if (purpose == .verify_email) 86400 else 3600;
        try self.exec("INSERT INTO auth_tokens(user_id,purpose,digest,expires_at) VALUES(?,?,?,?)", &.{ .{ .int = uid }, kind, .{ .text = &digest(&msg.token) }, .{ .int = now + ttl } });
        return msg;
    }
    pub fn resendVerification(self: Store, uid: i64, now: i64) !void {
        var buf: [254]u8 = undefined;
        var tx = try self.conn.begin();
        defer tx.deinit();
        const address = blk: {
            var rows = try self.query("SELECT email FROM users WHERE id=? AND email_verified_at IS NULL", &.{.{ .int = uid }});
            defer rows.deinit();
            if (!try rows.next()) return;
            break :blk try normalize(try rows.text(0), &buf);
        };
        const msg = try self.prepare(uid, address, .verify_email, now);
        try tx.commit();
        try self.notifier.send(msg);
    }
    pub fn requestPasswordReset(self: Store, email: Str, now: i64) !void {
        const start = std.Io.Timestamp.now(self.io, .awake);
        const result = self.recover(email, now);
        // Windows sleeps can wake before the .awake deadline; loop so the floor always holds.
        while (true) {
            const left = self.recovery_floor.nanoseconds - start.untilNow(self.io, .awake).nanoseconds;
            if (left <= 0) break;
            try self.io.sleep(.fromNanoseconds(left), .awake);
        }
        return result;
    }

    /// Enqueue or send a password reset without sleeping; pair with `recoveryDelayMs` and
    /// `ctx.deferAfter` on `epoll` so the timing floor does not stall other visitors.
    pub fn startPasswordReset(self: Store, email: Str, now: i64) !void {
        return self.recover(email, now);
    }

    /// Remaining milliseconds until `recovery_floor` has elapsed since `start`.
    pub fn recoveryDelayMs(self: Store, start: std.Io.Timestamp) u32 {
        const left = self.recovery_floor.nanoseconds - start.untilNow(self.io, .awake).nanoseconds;
        if (left <= 0) return 0;
        const ms = @divTrunc(left + std.time.ns_per_ms - 1, std.time.ns_per_ms);
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }

    /// Process a password reset and enforce `recovery_floor` via `ctx.deferAfter`, avoiding
    /// reactor stalls on the Linux `epoll` backend. A failed delivery is logged and still waits for
    /// `callback`, because answering early would reveal that the account exists.
    pub fn requestPasswordResetDeferred(
        self: Store,
        ctx: *b.Context,
        email: Str,
        now: i64,
        state: anytype,
        comptime callback: fn (*b.Context, @TypeOf(state)) anyerror!void,
    ) !void {
        const start = std.Io.Timestamp.now(self.io, .awake);
        self.recover(email, now) catch |err| {
            if (err == error.Canceled) return err;
            std.log.warn("could not process a recovery request: {t}", .{err});
        };
        try ctx.deferAfter(self.recoveryDelayMs(start), state, callback);
    }
    fn recover(self: Store, email: Str, now: i64) !void {
        var buf: [254]u8 = undefined;
        const address = normalize(email, &buf) catch return;
        const uid = blk: {
            var rows = try self.query("SELECT id FROM users WHERE email=?", &.{.{ .text = address }});
            defer rows.deinit();
            if (!try rows.next()) return;
            break :blk try rows.int(0);
        };
        var tx = try self.conn.begin();
        defer tx.deinit();
        const msg = try self.prepare(uid, address, .reset_password, now);
        try tx.commit();
        try self.notifier.send(msg);
    }
    fn consume(self: Store, code: Str, purpose: notify.Purpose, now: i64) !i64 {
        if (code.len != 64) return error.InvalidToken;
        const key = digest(code);
        const args = [_]db.Value{ .{ .text = &key }, .{ .text = @tagName(purpose) }, .{ .int = now } };
        const predicate = " WHERE digest=? AND purpose=? AND expires_at>?";
        const uid = blk: {
            var rows = try self.query("SELECT user_id FROM auth_tokens" ++ predicate, &args);
            defer rows.deinit();
            if (!try rows.next()) return error.InvalidToken;
            break :blk try rows.int(0);
        };
        try self.exec("DELETE FROM auth_tokens" ++ predicate, &args);
        if (self.conn.changes() != 1) return error.InvalidToken;
        return uid;
    }
    pub fn verifyEmail(self: Store, code: Str, now: i64) !void {
        var tx = try self.conn.begin();
        defer tx.deinit();
        const uid = try self.consume(code, .verify_email, now);
        try self.exec("UPDATE users SET email_verified_at=? WHERE id=?", &.{ .{ .int = now }, .{ .int = uid } });
        try tx.commit();
    }
    pub fn resetPassword(self: Store, code: Str, password: Str, now: i64) !void {
        var tx = try self.conn.begin();
        defer tx.deinit();
        const uid = try self.consume(code, .reset_password, now);
        var buf: [256]u8 = undefined;
        try self.exec("UPDATE users SET password_hash=? WHERE id=?", &.{ .{ .text = try self.hash(password, &buf) }, .{ .int = uid } });
        try self.revokeSessions(uid);
        try self.revokeTokens(uid);
        try self.revokeCodes(uid);
        try tx.commit();
    }

    /// Verify `old_password`, set `new_password`, revoke API tokens and pending reset and email-change
    /// codes, and revoke every session except `keep_session` (when provided and stateful).
    pub fn changePassword(self: Store, uid: i64, old_password: Str, new_password: Str, keep_session: ?Session) !void {
        if (old_password.len > 256) return error.InvalidCredentials;
        var current_hash: [256]u8 = undefined;
        const hash_len = blk: {
            var rows = try self.query("SELECT password_hash FROM users WHERE id=?", &.{.{ .int = uid }});
            defer rows.deinit();
            if (!try rows.next()) return error.InvalidCredentials;
            const raw = try rows.text(0);
            if (raw.len > current_hash.len) return error.InvalidCredentials;
            @memcpy(current_hash[0..raw.len], raw);
            break :blk raw.len;
        };
        argon.strVerify(current_hash[0..hash_len], old_password, .{ .allocator = self.gpa }, self.io) catch |err| switch (err) {
            error.PasswordVerificationFailed => return error.InvalidCredentials,
            else => return err,
        };
        var encoded: [256]u8 = undefined;
        const hashed = try self.hash(new_password, &encoded);
        var tx = try self.conn.begin();
        defer tx.deinit();
        try self.exec("UPDATE users SET password_hash=? WHERE id=?", &.{ .{ .text = hashed }, .{ .int = uid } });
        if (keep_session) |keep| {
            if (!keep.stateless) {
                try self.exec("DELETE FROM sessions WHERE user_id=? AND digest!=?", &.{ .{ .int = uid }, .{ .text = &keep.key } });
            } else {
                try self.revokeSessions(uid);
            }
        } else {
            try self.revokeSessions(uid);
        }
        try self.revokeTokens(uid);
        try self.revokeCodes(uid);
        try tx.commit();
    }

    /// Queue a confirmation token to change `uid`'s email to `new_email`. Requires `auth.schema_v2`.
    pub fn requestEmailChange(self: Store, uid: i64, new_email: Str, now: i64) !void {
        var buf: [254]u8 = undefined;
        const address = try normalize(new_email, &buf);
        {
            var rows = try self.query("SELECT id FROM users WHERE email=?", &.{.{ .text = address }});
            defer rows.deinit();
            if (try rows.next()) return error.Constraint;
        }
        var tx = try self.conn.begin();
        defer tx.deinit();
        var msg = Message{ .purpose = .change_email, .token = try random(self.io), .len = address.len };
        @memcpy(msg.address[0..address.len], address);
        const kind = db.Value{ .text = @tagName(notify.Purpose.change_email) };
        try self.exec("DELETE FROM auth_tokens WHERE user_id=? AND purpose=?", &.{ .{ .int = uid }, kind });
        try self.exec("INSERT INTO auth_tokens(user_id,purpose,digest,expires_at,payload) VALUES(?,?,?,?,?)", &.{
            .{ .int = uid },
            kind,
            .{ .text = &digest(&msg.token) },
            .{ .int = now + 3600 },
            .{ .text = address },
        });
        try tx.commit();
        try self.notifier.send(msg);
    }

    /// Confirm an email change token issued by `requestEmailChange`, returning the updated user ID.
    /// Password reset codes sent to the old address stop working.
    pub fn confirmEmailChange(self: Store, code: Str, now: i64) !i64 {
        if (code.len != 64) return error.InvalidToken;
        const key = digest(code);
        const args = [_]db.Value{ .{ .text = &key }, .{ .text = @tagName(notify.Purpose.change_email) }, .{ .int = now } };
        const predicate = " WHERE digest=? AND purpose=? AND expires_at>?";
        var tx = try self.conn.begin();
        defer tx.deinit();
        var email_buf: [254]u8 = undefined;
        var email_len: usize = 0;
        const uid = blk: {
            var rows = try self.query("SELECT user_id,payload FROM auth_tokens" ++ predicate, &args);
            defer rows.deinit();
            if (!try rows.next()) return error.InvalidToken;
            if (try rows.isNull(1)) return error.InvalidToken;
            const raw = try rows.text(1);
            if (raw.len > email_buf.len) return error.InvalidEmail;
            @memcpy(email_buf[0..raw.len], raw);
            email_len = raw.len;
            break :blk try rows.int(0);
        };
        try self.exec("DELETE FROM auth_tokens" ++ predicate, &args);
        if (self.conn.changes() != 1) return error.InvalidToken;
        try self.exec("UPDATE users SET email=?, email_verified_at=? WHERE id=?", &.{ .{ .text = email_buf[0..email_len] }, .{ .int = now }, .{ .int = uid } });
        try self.revokeCodes(uid);
        try tx.commit();
        return uid;
    }

    /// Delete the user account; cascading foreign keys remove sessions and tokens.
    pub fn deleteUser(self: Store, uid: i64) !bool {
        try self.exec("DELETE FROM users WHERE id=?", &.{.{ .int = uid }});
        return self.conn.changes() > 0;
    }

    /// List active sessions for `uid`. Caller owns the returned slice (`gpa.free`).
    pub fn sessions(self: Store, uid: i64, gpa: std.mem.Allocator, now: i64, current_session: ?Session) ![]SessionInfo {
        var rows = try self.query("SELECT id,digest,expires_at,remember FROM sessions WHERE user_id=? AND expires_at>? ORDER BY id DESC", &.{ .{ .int = uid }, .{ .int = now } });
        defer rows.deinit();
        var out: std.ArrayList(SessionInfo) = .empty;
        errdefer out.deinit(gpa);
        while (try rows.next()) {
            const key = try rows.text(1);
            const is_current = if (current_session) |cur| !cur.stateless and equal(cur.key, key) else false;
            try out.append(gpa, .{
                .id = try rows.int(0),
                .expires_at = try rows.int(2),
                .remember = try rows.int(3) != 0,
                .current = is_current,
            });
        }
        return out.toOwnedSlice(gpa);
    }

    /// Revoke a single session owned by `uid` by its database `id`.
    pub fn revokeSession(self: Store, uid: i64, id: i64) !bool {
        try self.exec("DELETE FROM sessions WHERE user_id=? AND id=?", &.{ .{ .int = uid }, .{ .int = id } });
        return self.conn.changes() > 0;
    }

    pub fn issue(self: Store, previous: ?Session, uid: ?i64, remember: bool, now: i64) !Issued {
        if (remember and uid == null) return error.InvalidSession;
        const token = try random(self.io);
        const ttl: i64 = if (remember) persistent else lifetime;
        const session = Session{ .key = digest(&token), .csrf = try random(self.io), .user_id = uid, .remember = remember, .expires_at = now + ttl };
        var tx = try self.conn.begin();
        defer tx.deinit();
        try self.exec("DELETE FROM sessions WHERE expires_at<=?", &.{.{ .int = now }});
        if (previous) |old| {
            try self.revoke(old);
            if (self.conn.changes() != 1) return error.ExpiredSession;
        }
        try self.exec("INSERT INTO sessions(digest,csrf,user_id,remember,expires_at) VALUES(?,?,?,?,?)", &.{ .{ .text = &session.key }, .{ .text = &session.csrf }, if (uid) |id| .{ .int = id } else .null, .{ .int = @intFromBool(remember) }, .{ .int = session.expires_at } });
        try tx.commit();
        return .{ .token = token, .session = session };
    }

    pub fn find(self: Store, token: Str, now: i64) !?Session {
        if (token.len != 64) return null;
        const key = digest(token);
        var rows = try self.query("SELECT user_id,csrf,remember,expires_at FROM sessions WHERE digest=? AND expires_at>?", &.{ .{ .text = &key }, .{ .int = now } });
        defer rows.deinit();
        if (!try rows.next()) return null;
        const csrf = try rows.text(1);
        if (csrf.len != 64) return error.InvalidSession;
        return .{
            .key = key,
            .csrf = csrf[0..64].*,
            .user_id = if (try rows.isNull(0)) null else try rows.int(0),
            .remember = try rows.int(2) != 0,
            .expires_at = try rows.int(3),
        };
    }
    pub fn renew(self: Store, session: Session, now: i64) !void {
        if (!session.remember) return;
        try self.exec("UPDATE sessions SET expires_at=? WHERE digest=? AND expires_at>? AND expires_at<?", &.{ .{ .int = now + persistent }, .{ .text = &session.key }, .{ .int = now }, .{ .int = now + persistent } });
    }
    pub fn revoke(self: Store, session: Session) !void {
        try self.exec("DELETE FROM sessions WHERE digest=?", &.{.{ .text = &session.key }});
    }
    pub fn revokeSessions(self: Store, uid: i64) !void {
        try self.exec("DELETE FROM sessions WHERE user_id=?", &.{.{ .int = uid }});
    }

    pub fn createToken(self: Store, uid: i64, scopes: ?Str, expires: ?i64) !Credential {
        if (scopes) |list| {
            if (list.len > 512) return error.InvalidScope;
            for (list) |c| if (c < 32 or c > 126) return error.InvalidScope;
        }
        const secret = try random(self.io);
        const Model = struct {
            id: i64 = 0,
            user_id: i64,
            digest: Str,
            scopes: ?Str,
            expires_at: ?i64,
            pub const table = "api_tokens";
        };
        const id = try db.insert(Model, self.conn, .{ .user_id = uid, .digest = &digest(&secret), .scopes = scopes, .expires_at = expires });
        var token: Credential = .{ .id = id, .len = 0 };
        token.len = (try std.fmt.bufPrint(&token.bytes, "bzg_{d}_{s}", .{ id, &secret })).len;
        return token;
    }
    pub fn resolveToken(self: Store, value: Str, now: i64) !?Access {
        if (!std.mem.startsWith(u8, value, "bzg_") or value.len < 70 or value.len > 88) return null;
        const sep = value.len - 65;
        if (value[sep] != '_' or value[4] == '0') return null;
        for (value[4..sep]) |c| if (!std.ascii.isDigit(c)) return null;
        const id = std.fmt.parseInt(i64, value[4..sep], 10) catch return null;
        const token = blk: {
            var rows = try self.query("SELECT user_id,digest,scopes FROM api_tokens WHERE id=? AND (expires_at IS NULL OR expires_at>?)", &.{ .{ .int = id }, .{ .int = now } });
            defer rows.deinit();
            if (!try rows.next() or !equal(digest(value[sep + 1 ..]), try rows.text(1))) return null;
            var access = Access{ .id = id, .user_id = try rows.int(0) };
            if (!try rows.isNull(2)) {
                const list = try rows.text(2);
                if (list.len > access.scopes.len) return error.InvalidScope;
                @memcpy(access.scopes[0..list.len], list);
                access.len = list.len;
            }
            break :blk access;
        };
        try self.exec("UPDATE api_tokens SET last_used_at=? WHERE id=?", &.{ .{ .int = now }, .{ .int = id } });
        return token;
    }
    pub fn revokeToken(self: Store, uid: i64, id: i64) !void {
        try self.exec("DELETE FROM api_tokens WHERE user_id=? AND id=?", &.{ .{ .int = uid }, .{ .int = id } });
    }
    pub fn revokeTokens(self: Store, uid: i64) !void {
        try self.exec("DELETE FROM api_tokens WHERE user_id=?", &.{.{ .int = uid }});
    }
    /// Emailed codes that can take over the account. A verification code cannot, so it stays valid.
    fn revokeCodes(self: Store, uid: i64) !void {
        try self.exec("DELETE FROM auth_tokens WHERE user_id=? AND purpose<>'verify_email'", &.{.{ .int = uid }});
    }
};

pub fn can(comptime Policy: type, actor: anytype, action: Policy.Action, resource: anytype) bool {
    if (@typeInfo(Policy.Action) != .@"enum") @compileError("Policy.Action must be an enum");
    if (@hasDecl(Policy, "before")) if (Policy.before(actor, action, resource)) |decision| return decision;
    return Policy.allow(actor, action, resource);
}
pub fn authorize(comptime Policy: type, ctx: *b.Context, actor: anytype, action: Policy.Action, resource: anytype) !bool {
    if (can(Policy, actor, action, resource)) return true;
    try ctx.refuse(.forbidden, "Forbidden");
    return false;
}
pub fn timestamp(ctx: *const b.Context) i64 {
    return std.Io.Clock.real.now(ctx.io).toSeconds();
}

pub fn bearer(store: Store, ctx: *b.Context, scope: ?Str) !?Access {
    const header = ctx.header("authorization") orelse "";
    if (header.len > 7 and std.ascii.eqlIgnoreCase(header[0..7], "Bearer ")) {
        if (try store.resolveToken(header[7..], timestamp(ctx))) |token| {
            if (scope == null or token.can(scope.?)) return token;
            try ctx.refuse(.forbidden, "Insufficient scope");
            return null;
        }
    }
    ctx.response.bearer_challenge = true;
    try ctx.refuse(.unauthorized, "Bearer token required");
    return null;
}

pub const Browser = struct {
    secure: bool = true,
    /// When set, anonymous `visitor` calls issue a signed stateless guest cookie instead of writing
    /// a `sessions` row on every unauthenticated visit.
    keyring: ?*const b.keys.Keyring = null,
    /// Seconds before a remembered session is renewed in the database and its cookie re-emitted.
    renew_after: i64 = renew_interval,

    const guest_purpose = "bazig.guest";

    pub fn cookieName(self: Browser) Str {
        return if (self.secure) "__Host-bazig_session" else "bazig_session";
    }
    fn set(self: Browser, ctx: *b.Context, token: Str, remember: bool) !void {
        var buf: [256]u8 = undefined;
        const age = if (token.len == 0) "; Max-Age=0" else if (remember) std.fmt.comptimePrint("; Max-Age={d}", .{persistent}) else "";
        try ctx.setCookie(try std.fmt.bufPrint(&buf, "{s}={s}; HttpOnly; SameSite=Lax; Path=/{s}{s}", .{ self.cookieName(), token, age, if (self.secure) "; Secure" else "" }));
    }
    pub fn current(self: Browser, ctx: *b.Context, store: Store) !?Session {
        const token = ctx.soleCookie(self.cookieName()) orelse return null;
        const ts = timestamp(ctx);
        if (token.len == 64) {
            var session = try store.find(token, ts) orelse return null;
            if (session.remember and session.expires_at <= ts + persistent - self.renew_after) {
                try store.renew(session, ts);
                if (store.conn.changes() == 0) {
                    // Another request may have renewed or revoked the session first.
                    session = try store.find(token, ts) orelse return null;
                } else {
                    session.expires_at = ts + persistent;
                }
                try self.set(ctx, token, true);
            }
            return session;
        }
        if (self.keyring) |ring| {
            const payload = ring.unsign(guest_purpose, token) orelse return null;
            if (!std.mem.startsWith(u8, payload, "g:")) return null;
            const rest = payload[2..];
            const sep = std.mem.findScalar(u8, rest, ':') orelse return null;
            const issued_at = std.fmt.parseInt(i64, rest[0..sep], 10) catch return null;
            const csrf = rest[sep + 1 ..];
            if (csrf.len != 64 or ts < issued_at - 60 or ts - issued_at > lifetime) return null;
            return .{ .key = @splat(0), .csrf = csrf[0..64].*, .user_id = null, .remember = false, .expires_at = issued_at + lifetime, .stateless = true };
        }
        return null;
    }
    pub fn visitor(self: Browser, ctx: *b.Context, store: Store) !Session {
        if (try self.current(ctx, store)) |session| return session;
        const ts = timestamp(ctx);
        if (self.keyring) |ring| {
            const csrf = try random(store.io);
            var raw_buf: [96]u8 = undefined;
            const payload = try std.fmt.bufPrint(&raw_buf, "g:{d}:{s}", .{ ts, &csrf });
            const signed = try ring.sign(ctx.allocator(), guest_purpose, payload);
            try self.set(ctx, signed, false);
            return .{ .key = @splat(0), .csrf = csrf, .user_id = null, .remember = false, .expires_at = ts + lifetime, .stateless = true };
        }
        const guest = try store.issue(null, null, false, ts);
        try self.set(ctx, &guest.token, false);
        return guest.session;
    }
    /// Reuse or create a session and reply with its CSRF token and nullable user ID.
    pub fn bootstrap(self: Browser, ctx: *b.Context, store: Store) !void {
        const session = try self.visitor(ctx, store);
        ctx.response.no_store = true;
        try ctx.json(.{ .csrf = @as(Str, &session.csrf), .user_id = session.user_id });
    }
    pub fn login(self: Browser, ctx: *b.Context, store: Store, previous: Session, email: Str, password: Str, remember: bool) !void {
        const uid = try store.authenticate(email, password);
        const signed = try store.issue(if (previous.stateless) null else previous, uid, remember, timestamp(ctx));
        try self.set(ctx, &signed.token, remember);
    }
    pub fn logout(self: Browser, ctx: *b.Context, store: Store, session: Session) !void {
        if (!session.stateless) try store.revoke(session);
        try self.set(ctx, "", false);
    }
    pub fn verifyCsrf(ctx: *b.Context, session: Session, form: ?b.Form) !bool {
        const token = ctx.header("X-CSRF-Token") orelse if (form) |fields| fields.get("_csrf") orelse "" else "";
        if (session.matches(token)) return true;
        try ctx.refuse(.forbidden, "Reload the form and try again.");
        return false;
    }
};
