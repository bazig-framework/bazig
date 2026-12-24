//! Zero heap allocations; verifies server proof in constant time.
const std = @import("std");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

const max_iterations: u32 = 1_000_000;

pub const Client = struct {
    nonce_buf: [64]u8 = undefined,
    nonce_len: usize = 0,
    first_bare_buf: [96]u8 = undefined,
    first_bare_len: usize = 0,
    expected_server_sig: [32]u8 = undefined,
    has_expected: bool = false,

    pub fn init(io: std.Io) Client {
        var raw: [18]u8 = undefined;
        io.random(&raw);
        var encoded: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&encoded, &raw);
        return initWithNonce(&encoded);
    }

    pub fn initWithNonce(nonce: []const u8) Client {
        var c: Client = .{};
        const len = @min(nonce.len, c.nonce_buf.len);
        @memcpy(c.nonce_buf[0..len], nonce[0..len]);
        c.nonce_len = len;
        return c;
    }

    pub fn firstMessage(c: *Client, user: []const u8, out: []u8) ![]const u8 {
        const bare = std.fmt.bufPrint(&c.first_bare_buf, "n={s},r={s}", .{ user, c.nonce_buf[0..c.nonce_len] }) catch return error.Protocol;
        c.first_bare_len = bare.len;
        return std.fmt.bufPrint(out, "n,,{s}", .{bare}) catch return error.Protocol;
    }

    pub fn step(c: *Client, password: []const u8, server_first: []const u8, out: []u8) ![]const u8 {
        var server_nonce: ?[]const u8 = null;
        var salt_b64: ?[]const u8 = null;
        var iterations: ?u32 = null;

        var parts = std.mem.splitScalar(u8, server_first, ',');
        while (parts.next()) |part| {
            if (part.len < 2 or part[1] != '=') continue;
            switch (part[0]) {
                'r' => server_nonce = part[2..],
                's' => salt_b64 = part[2..],
                'i' => iterations = std.fmt.parseInt(u32, part[2..], 10) catch return error.Protocol,
                else => {},
            }
        }
        const r = server_nonce orelse return error.Protocol;
        const s_b64 = salt_b64 orelse return error.Protocol;
        const iters = iterations orelse return error.Protocol;
        if (iters == 0 or iters > max_iterations) return error.Protocol;
        const client_nonce = c.nonce_buf[0..c.nonce_len];
        if (!std.mem.startsWith(u8, r, client_nonce) or r.len <= client_nonce.len) return error.AuthFailed;

        var salt_buf: [128]u8 = undefined;
        const salt_len = std.base64.standard.Decoder.calcSizeForSlice(s_b64) catch return error.Protocol;
        if (salt_len > salt_buf.len) return error.Protocol;
        std.base64.standard.Decoder.decode(salt_buf[0..salt_len], s_b64) catch return error.Protocol;
        const salt = salt_buf[0..salt_len];

        const salted_password = hi(password, salt, iters);
        var client_key: [32]u8 = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted_password);
        var stored_key: [32]u8 = undefined;
        Sha256.hash(&client_key, &stored_key, .{});
        var server_key: [32]u8 = undefined;
        HmacSha256.create(&server_key, "Server Key", &salted_password);

        var final_no_proof_buf: [256]u8 = undefined;
        const final_no_proof = std.fmt.bufPrint(&final_no_proof_buf, "c=biws,r={s}", .{r}) catch return error.Protocol;

        var client_sig_mac = HmacSha256.init(&stored_key);
        client_sig_mac.update(c.first_bare_buf[0..c.first_bare_len]);
        client_sig_mac.update(",");
        client_sig_mac.update(server_first);
        client_sig_mac.update(",");
        client_sig_mac.update(final_no_proof);
        var client_sig: [32]u8 = undefined;
        client_sig_mac.final(&client_sig);

        var proof: [32]u8 = undefined;
        for (0..32) |i| proof[i] = client_key[i] ^ client_sig[i];

        var server_sig_mac = HmacSha256.init(&server_key);
        server_sig_mac.update(c.first_bare_buf[0..c.first_bare_len]);
        server_sig_mac.update(",");
        server_sig_mac.update(server_first);
        server_sig_mac.update(",");
        server_sig_mac.update(final_no_proof);
        server_sig_mac.final(&c.expected_server_sig);
        c.has_expected = true;

        var proof_b64: [44]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&proof_b64, &proof);
        return std.fmt.bufPrint(out, "{s},p={s}", .{ final_no_proof, &proof_b64 }) catch return error.Protocol;
    }

    /// Verify `server-final-message` (`v=<base64>`) in constant time.
    pub fn verifyServerFinal(c: *const Client, server_final: []const u8) !void {
        if (!c.has_expected) return error.Protocol;
        if (!std.mem.startsWith(u8, server_final, "v=")) return error.Protocol;
        const v_b64 = server_final[2..];
        var sig: [32]u8 = undefined;
        const len = std.base64.standard.Decoder.calcSizeForSlice(v_b64) catch return error.Protocol;
        if (len != 32) return error.AuthFailed;
        std.base64.standard.Decoder.decode(&sig, v_b64) catch return error.Protocol;
        if (!std.crypto.timing_safe.eql([32]u8, sig, c.expected_server_sig)) return error.AuthFailed;
    }
};

fn hi(password: []const u8, salt: []const u8, iterations: u32) [32]u8 {
    var mac = HmacSha256.init(password);
    mac.update(salt);
    mac.update(&.{ 0, 0, 0, 1 });
    var u: [32]u8 = undefined;
    mac.final(&u);
    var acc = u;
    var i: u32 = 1;
    while (i < iterations) : (i += 1) {
        var next_u: [32]u8 = undefined;
        HmacSha256.create(&next_u, &u, password);
        u = next_u;
        for (0..32) |k| acc[k] ^= u[k];
    }
    return acc;
}
