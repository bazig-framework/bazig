const std = @import("std");
const Sha1 = std.crypto.hash.Sha1;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Certificate = std.crypto.Certificate;
const der = Certificate.der;
const rsa = Certificate.rsa;

pub fn cachingSha2Scramble(password: []const u8, salt: []const u8) [32]u8 {
    var stage1: [32]u8 = undefined;
    Sha256.hash(password, &stage1, .{});
    var stage2: [32]u8 = undefined;
    Sha256.hash(&stage1, &stage2, .{});

    var hasher = Sha256.init(.{});
    hasher.update(&stage2);
    hasher.update(salt);
    var stage3: [32]u8 = undefined;
    hasher.final(&stage3);

    var out: [32]u8 = undefined;
    for (0..32) |i| out[i] = stage1[i] ^ stage3[i];
    return out;
}

pub fn nativePasswordScramble(password: []const u8, salt: []const u8) [20]u8 {
    var stage1: [20]u8 = undefined;
    Sha1.hash(password, &stage1, .{});
    var stage2: [20]u8 = undefined;
    Sha1.hash(&stage1, &stage2, .{});

    var hasher = Sha1.init(.{});
    hasher.update(salt);
    hasher.update(&stage2);
    var stage3: [20]u8 = undefined;
    hasher.final(&stage3);

    var out: [20]u8 = undefined;
    for (0..20) |i| out[i] = stage1[i] ^ stage3[i];
    return out;
}

pub fn encryptPasswordPem(io: std.Io, pem: []const u8, password: []const u8, salt: []const u8, out: []u8) ![]const u8 {
    if (salt.len == 0) return error.AuthFailed;
    const begin_marker = "-----BEGIN PUBLIC KEY-----";
    const end_marker = "-----END PUBLIC KEY-----";
    const start = (std.mem.find(u8, pem, begin_marker) orelse return error.AuthFailed) + begin_marker.len;
    const end = std.mem.findPos(u8, pem, start, end_marker) orelse return error.AuthFailed;

    var der_buf: [2048]u8 = undefined;
    const b64 = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const der_len = b64.calcSizeUpperBound(end - start);
    if (der_len > der_buf.len) return error.AuthFailed;
    const written = b64.decode(&der_buf, pem[start..end]) catch return error.AuthFailed;
    const spki = der_buf[0..written];

    const outer = der.Element.parse(spki, 0) catch return error.AuthFailed;
    if (outer.identifier.tag != .sequence) return error.AuthFailed;
    const alg = der.Element.parse(spki, outer.slice.start) catch return error.AuthFailed;
    const bits = der.Element.parse(spki, alg.slice.end) catch return error.AuthFailed;
    if (bits.identifier.tag != .bitstring or bits.slice.end <= bits.slice.start + 1) return error.AuthFailed;
    const rsa_der = spki[bits.slice.start + 1 .. bits.slice.end];
    const comps = rsa.PublicKey.parseDer(rsa_der) catch return error.AuthFailed;
    const k = comps.modulus.len;
    if (k < 64 or k > 512 or k > out.len) return error.AuthFailed;

    var plain_buf: [512]u8 = undefined;
    const m_len = password.len + 1;
    const h_len = Sha1.digest_length;
    if (m_len > k - 2 * h_len - 2) return error.AuthFailed;
    @memcpy(plain_buf[0..password.len], password);
    plain_buf[password.len] = 0;
    for (0..m_len) |i| plain_buf[i] ^= salt[i % salt.len];

    var em: [512]u8 = @splat(0);
    const db_len = k - h_len - 1;
    var seed: [h_len]u8 = undefined;
    io.random(&seed);

    var db_buf: [512]u8 = @splat(0);
    Sha1.hash("", db_buf[0..h_len], .{});
    db_buf[db_len - m_len - 1] = 0x01;
    @memcpy(db_buf[db_len - m_len .. db_len], plain_buf[0..m_len]);

    var mask_buf: [512]u8 = undefined;
    mgf1Sha1(&seed, mask_buf[0..db_len]);
    for (0..db_len) |i| db_buf[i] ^= mask_buf[i];

    var seed_mask: [h_len]u8 = undefined;
    mgf1Sha1(db_buf[0..db_len], &seed_mask);
    em[0] = 0x00;
    for (0..h_len) |i| em[1 + i] = seed[i] ^ seed_mask[i];
    @memcpy(em[1 + h_len .. k], db_buf[0..db_len]);

    const pk = rsa.PublicKey.fromBytes(comps.exponent, comps.modulus) catch return error.AuthFailed;
    const Modulus = std.crypto.ff.Modulus(4096);
    const m = Modulus.Fe.fromBytes(pk.n, em[0..k], .big) catch return error.AuthFailed;
    const c = pk.n.powPublic(m, pk.e) catch return error.AuthFailed;
    c.toBytes(out[0..k], .big) catch return error.AuthFailed;
    return out[0..k];
}

fn mgf1Sha1(seed: []const u8, out: []u8) void {
    var offset: usize = 0;
    var counter: u32 = 0;
    while (offset < out.len) : (counter += 1) {
        var h = Sha1.init(.{});
        h.update(seed);
        var ctr: [4]u8 = undefined;
        std.mem.writeInt(u32, &ctr, counter, .big);
        h.update(&ctr);
        var digest: [Sha1.digest_length]u8 = undefined;
        h.final(&digest);
        const take = @min(out.len - offset, digest.len);
        @memcpy(out[offset .. offset + take], digest[0..take]);
        offset += take;
    }
}
