const std = @import("std");
const bazig = @import("bazig");
const db = @import("root.zig");
const argon = std.crypto.pwhash.argon2;
const Sha = std.crypto.hash.sha2.Sha256;

pub const schema: db.Migration = .{ .id = "0001_identity", .up = @embedFile("identity.up.sql"), .down = @embedFile("identity.down.sql") };

/// Absolute session lifetime in seconds, counted from sign-in or the guest visit.
pub const lifetime = 7200;
pub const csrf_field = "_csrf";

const Token = [64]u8;

// Verified when a username is unknown, so that both login failures cost one Argon2id check.
const dummy_hash = "$argon2id$v=19$m=19456,t=2,p=1$kn3Ll7ONG2TSDPwumCyC/FSWeJYDaJnTYVjcx6d98vM$0ncZl20qxU46qiff+NKzshvjQTh7jpadYLks0PMtd4k";

/// Hashing allocates about 19 MiB from `gpa`.
pub fn register(conn: db.Connection, io: std.Io, gpa: std.mem.Allocator, name: []const u8, password: []const u8) !void {
    if (name.len < 3 or name.len > 40) return error.InvalidName;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidName;
    if (password.len < 12 or password.len > 256) return error.InvalidPassword;
    var buffer: [256]u8 = undefined;
    const encoded = try argon.strHash(password, .{ .allocator = gpa, .params = .owasp_2id }, &buffer, io);
    try conn.exec("INSERT INTO users(username,password_hash) VALUES(?,?)", &.{ .{ .text = name }, .{ .text = encoded } });
}

/// The user ID for valid credentials, otherwise `error.InvalidCredentials`. Verification allocates
/// about 19 MiB from `gpa`.
pub fn authenticate(conn: db.Connection, io: std.Io, gpa: std.mem.Allocator, name: []const u8, password: []const u8) !i64 {
    if (name.len > 40 or password.len > 256) return error.InvalidCredentials;
    var rows = try conn.query("SELECT id,password_hash FROM users WHERE username=?", &.{.{ .text = name }});
    defer rows.deinit();
    const found = try rows.next();
    argon.strVerify(if (found) try rows.text(1) else dummy_hash, password, .{ .allocator = gpa }, io) catch |err| switch (err) {
        error.PasswordVerificationFailed => return error.InvalidCredentials,
        else => return err,
    };
    if (!found) return error.InvalidCredentials;
    return rows.int(0);
}

pub const Session = struct {
    digest: [32]u8,
    csrf: Token,
    user_id: ?i64,

    /// Constant-time comparison with a submitted token.
    pub fn matches(session: Session, token: []const u8) bool {
        if (token.len != 64) return false;
        return std.crypto.timing_safe.eql(Token, session.csrf, token[0..64].*);
    }
};

fn randomToken(io: std.Io) !Token {
    var bytes: [32]u8 = undefined;
    try io.randomSecure(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

fn digest(token: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    Sha.hash(token, &hash, .{});
    return hash;
}

/// The browser token and the CSRF token of a new session.
pub const Issued = struct { token: Token, csrf: Token };

/// Create a session that expires `lifetime` seconds after `now`, deleting expired sessions and
/// `previous` in the same transaction.
pub fn issue(conn: db.Connection, io: std.Io, previous: ?Session, user: ?i64, now: i64) !Issued {
    const issued: Issued = .{ .token = try randomToken(io), .csrf = try randomToken(io) };
    var tx = try conn.begin();
    defer tx.deinit();
    try conn.exec("DELETE FROM sessions WHERE expires_at<=?", &.{.{ .int = now }});
    if (previous) |old| {
        try revoke(conn, old);
        if (conn.changes() != 1) return error.ExpiredSession;
    }
    try conn.exec("INSERT INTO sessions(digest,csrf,user_id,expires_at) VALUES(?,?,?,?)", &.{
        .{ .blob = &digest(&issued.token) },
        .{ .text = &issued.csrf },
        if (user) |id| .{ .int = id } else .null,
        .{ .int = now + lifetime },
    });
    try tx.commit();
    return issued;
}

pub fn find(conn: db.Connection, token: []const u8, now: i64) !?Session {
    if (token.len != 64) return null;
    const key = digest(token);
    var rows = try conn.query("SELECT user_id,csrf FROM sessions WHERE digest=? AND expires_at>?", &.{ .{ .blob = &key }, .{ .int = now } });
    defer rows.deinit();
    if (!try rows.next()) return null;
    const csrf = try rows.text(1);
    if (csrf.len != 64) return error.InvalidSession;
    return .{ .digest = key, .csrf = csrf[0..64].*, .user_id = if (try rows.isNull(0)) null else try rows.int(0) };
}

pub fn revoke(conn: db.Connection, session: Session) !void {
    try conn.exec("DELETE FROM sessions WHERE digest=?", &.{.{ .blob = &session.digest }});
}

pub const Browser = struct {
    /// Allocates Argon2id memory for `login`. Must be thread-safe.
    gpa: std.mem.Allocator,
    secure: bool = false,
    login_path: []const u8 = "/login",

    fn now(ctx: *const bazig.Context) i64 {
        return std.Io.Clock.real.now(ctx.io).toSeconds();
    }

    pub fn cookieName(browser: Browser) []const u8 {
        return if (browser.secure) "__Host-bazig_session" else "bazig_session";
    }

    pub fn current(browser: Browser, ctx: *const bazig.Context, conn: db.Connection) !?Session {
        return find(conn, ctx.soleCookie(browser.cookieName()) orelse return null, now(ctx));
    }

    /// Use it to render a login form with a CSRF token.
    pub fn visitor(browser: Browser, ctx: *bazig.Context, conn: db.Connection) !Session {
        return try browser.current(ctx, conn) orelse browser.start(ctx, conn, null, null);
    }

    pub fn requireUserSession(browser: Browser, ctx: *bazig.Context, conn: db.Connection) !?Session {
        if (try browser.current(ctx, conn)) |session| if (session.user_id != null) return session;
        try ctx.redirect(browser.login_path);
        return null;
    }

    /// Accept the form when its `_csrf` field matches the session. Otherwise reply 403 and
    /// return false.
    pub fn verifyCsrf(_: Browser, ctx: *bazig.Context, session: Session, form: bazig.Form) !bool {
        if (session.matches(form.get(csrf_field) orelse "")) return true;
        ctx.status = .forbidden;
        try ctx.text("Invalid form token. Reload the page and try again.");
        return false;
    }

    pub fn login(browser: Browser, ctx: *bazig.Context, conn: db.Connection, session: Session, name: []const u8, password: []const u8) !bool {
        const id = authenticate(conn, ctx.io, browser.gpa, name, password) catch |err| switch (err) {
            error.InvalidCredentials => return false,
            else => return err,
        };
        _ = try browser.start(ctx, conn, session, id);
        return true;
    }

    pub fn logout(browser: Browser, ctx: *bazig.Context, conn: db.Connection, session: Session) !void {
        try revoke(conn, session);
        var buffer: [96]u8 = undefined;
        try ctx.setCookie(try std.fmt.bufPrint(&buffer, "{s}=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax{s}", .{ browser.cookieName(), browser.flags() }));
    }

    fn start(browser: Browser, ctx: *bazig.Context, conn: db.Connection, previous: ?Session, id: ?i64) !Session {
        const issued = try issue(conn, ctx.io, previous, id, now(ctx));
        var buffer: [160]u8 = undefined;
        try ctx.setCookie(try std.fmt.bufPrint(&buffer, "{s}={s}; Path=/; HttpOnly; SameSite=Lax{s}", .{ browser.cookieName(), &issued.token, browser.flags() }));
        return .{ .digest = digest(&issued.token), .csrf = issued.csrf, .user_id = id };
    }

    fn flags(browser: Browser) []const u8 {
        return if (browser.secure) "; Secure" else "";
    }
};
