const std = @import("std");
const bazig = @import("bazig");
const Bytes = []const u8;

const max_token = 64;
var token_buf: [max_token]u8 = undefined;
var token_len: std.atomic.Value(usize) = .init(0);
var boot_seq: std.atomic.Value(u64) = .init(0);

const reload_script =
    \\(() => {
    \\  let token = null;
    \\  let down = false;
    \\  const poll = async () => {
    \\    try {
    \\      const res = await fetch("/__bazig/reload", { cache: "no-store" });
    \\      if (!res.ok) return;
    \\      const next = await res.text();
    \\      if (token === null) token = next;
    \\      else if (next !== token || down) location.reload();
    \\      down = false;
    \\    } catch {
    \\      down = true;
    \\    }
    \\  };
    \\  poll();
    \\  setInterval(poll, 400);
    \\})();
    \\
;

/// `token` is borrowed only during `register`.
pub const DevReload = struct {
    enabled: bool = false,
    token: ?Bytes = null,

    pub const endpoint = "/__bazig/reload";
    pub const script_path = "/__bazig/reload.js";

    pub fn fromEnv(config: bazig.Config, env: *const std.process.Environ.Map) DevReload {
        const active = config.development and std.mem.eql(u8, env.get("BAZIG_DEV_RELOAD") orelse "", "1");
        return .{
            .enabled = active,
            .token = if (active) env.get("BAZIG_DEV_TOKEN") else null,
        };
    }

    pub fn register(self: DevReload, app: *bazig.Application) !bool {
        if (!app.config.development or !self.enabled) return false;
        const tok = if (self.token) |raw| blk: {
            if (raw.len == 0 or raw.len > max_token) return error.InvalidToken;
            for (raw) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidToken;
            break :blk raw;
        } else blk: {
            const seq = boot_seq.fetchAdd(1, .monotonic) + 1;
            var auto: [32]u8 = undefined;
            const formatted = std.fmt.bufPrint(&auto, "boot-{d}", .{seq}) catch unreachable;
            @memcpy(token_buf[0..formatted.len], formatted);
            token_len.store(formatted.len, .release);
            break :blk token_buf[0..formatted.len];
        };
        if (self.token != null) {
            @memcpy(token_buf[0..tok.len], tok);
            token_len.store(tok.len, .release);
        }
        try app.get(endpoint, handleToken);
        try app.get(script_path, handleScript);
        return true;
    }

    pub fn script(self: DevReload, out: *std.Io.Writer) !void {
        if (!self.enabled) return;
        try out.writeAll("<script defer src=\"" ++ script_path ++ "\"></script>");
    }

    fn handleToken(ctx: *bazig.Context) !void {
        const len = token_len.load(.acquire);
        ctx.response.no_store = true;
        try ctx.text(token_buf[0..len]);
    }

    fn handleScript(ctx: *bazig.Context) !void {
        try ctx.response.sendAsset(reload_script, "text/javascript; charset=utf-8", "no-store", "\"bazig-dev-reload-1\"");
    }
};
