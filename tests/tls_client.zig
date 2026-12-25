const std = @import("std");
const t = std.testing;
const tls = std.crypto.tls;
const TlsClient = @import("bazig_services").TlsClient;
const HttpClient = @import("bazig_services").HttpClient;

// One P-256 key signs every certificate, so only names and extensions decide each case.
// `root*` are self-signed roots, `ca`, `not_ca`, `cannot_sign` and `unmarked` share the name "issuer",
// `leaf` is a localhost certificate issued by "issuer". Valid from 2026 to 2100.
const root =
    \\MIIBNDCB26ADAgECAhQLtweBj4Ue0IBhmnmoYFOoDKGbyDAKBggqhkjOPQQDAjAPMQ0wCwYDVQQDDARyb290MCAXDTI2MDEw
    \\MTAwMDAwMFoYDzIxMDAwMTAxMDAwMDAwWjAPMQ0wCwYDVQQDDARyb290MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAESBNs
    \\faJ3sYjpmETncL24DKClNoaFKd0LmqjaZiYHoZ4iHfqsAOF6H36oCm6RLqCRjm/KrvvnS/nDqQ5Y6Oi6gqMTMBEwDwYDVR0T
    \\AQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBFAiEA5zroA1ZhqFk8yil1ceSM7wUQ6LiQVXel/h9221z5WEwCIGdoy7Ktseeu
    \\G7b2ftuChLdkAf1MHN5pwLaSU6Zy6l+k
;
const root_limited =
    \\MIIBNzCB3qADAgECAhQn5KQWbRvC3DtqE0NQ9l4GufCmVzAKBggqhkjOPQQDAjAPMQ0wCwYDVQQDDARyb290MCAXDTI2MDEw
    \\MTAwMDAwMFoYDzIxMDAwMTAxMDAwMDAwWjAPMQ0wCwYDVQQDDARyb290MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAESBNs
    \\faJ3sYjpmETncL24DKClNoaFKd0LmqjaZiYHoZ4iHfqsAOF6H36oCm6RLqCRjm/KrvvnS/nDqQ5Y6Oi6gqMWMBQwEgYDVR0T
    \\AQH/BAgwBgEB/wIBADAKBggqhkjOPQQDAgNIADBFAiEA6ynD3Z+OhlWz1mkI0L1N88BtW5uOAaeOBIesOMU+oS0CIDyK40s9
    \\C6RN7CxJwtdVyybVqj/goa5l/rMuUP6NIfNl
;
const root_v1 =
    \\MIIBGjCBwQIUKi272URbZJbNRB7kWzvTMlweOfUwCgYIKoZIzj0EAwIwDzENMAsGA1UEAwwEcm9vdDAgFw0yNjAxMDEwMDAw
    \\MDBaGA8yMTAwMDEwMTAwMDAwMFowDzENMAsGA1UEAwwEcm9vdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABEgTbH2id7GI
    \\6ZhE53C9uAygpTaGhSndC5qo2mYmB6GeIh36rADheh9+qApukS6gkY5vyq7750v5w6kOWOjouoIwCgYIKoZIzj0EAwIDSAAw
    \\RQIhAK7ZXGJ5Figvw1ixXdjG7TqpINKF9dfGKBnNlImNbUDXAiAawkDh1fHA6G0apoTeBjESO6pVto4DH0SquO/FEJaplg==
;
const pinned =
    \\MIIBUTCB+KADAgECAhRFEgnWg1DA52EbrDIZ1CUDVnBXXTAKBggqhkjOPQQDAjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwIBcN
    \\MjYwMTAxMDAwMDAwWhgPMjEwMDAxMDEwMDAwMDBaMBQxEjAQBgNVBAMMCWxvY2FsaG9zdDBZMBMGByqGSM49AgEGCCqGSM49
    \\AwEHA0IABEgTbH2id7GI6ZhE53C9uAygpTaGhSndC5qo2mYmB6GeIh36rADheh9+qApukS6gkY5vyq7750v5w6kOWOjouoKj
    \\JjAkMAwGA1UdEwEB/wQCMAAwFAYDVR0RBA0wC4IJbG9jYWxob3N0MAoGCCqGSM49BAMCA0gAMEUCIQCAvZb8MMdiMzWFMJx7
    \\sVv9c36UrfuZ5/MGm5oaIPKJRwIgTDYaxyUN2i8Q/Vg9IBS7Y7J+yGBlr3BN7b8IrXXg4Wc=
;
const ca =
    \\MIIBNzCB3aADAgECAgECMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBHJvb3QwIBcNMjYwMTAxMDAwMDAwWhgPMjEwMDAxMDEw
    \\MDAwMDBaMBExDzANBgNVBAMMBmlzc3VlcjBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABEgTbH2id7GI6ZhE53C9uAygpTaG
    \\hSndC5qo2mYmB6GeIh36rADheh9+qApukS6gkY5vyq7750v5w6kOWOjouoKjJjAkMBIGA1UdEwEB/wQIMAYBAf8CAQAwDgYD
    \\VR0PAQH/BAQDAgIEMAoGCCqGSM49BAMCA0kAMEYCIQC8sETc8cv44KRx6EW7Vw4Z6GsJEcyaw0vMXuo5S38AgwIhAOmLgTy+
    \\1nLn+RQcTWR/lZ9SDWfLu5gvvD5SwjeUTMsn
;
const not_ca =
    \\MIIBIDCBx6ADAgECAgEDMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBHJvb3QwIBcNMjYwMTAxMDAwMDAwWhgPMjEwMDAxMDEw
    \\MDAwMDBaMBExDzANBgNVBAMMBmlzc3VlcjBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABEgTbH2id7GI6ZhE53C9uAygpTaG
    \\hSndC5qo2mYmB6GeIh36rADheh9+qApukS6gkY5vyq7750v5w6kOWOjouoKjEDAOMAwGA1UdEwEB/wQCMAAwCgYIKoZIzj0E
    \\AwIDSAAwRQIgJqyPl9OnfbtpDtgFcnO4hpEL2A7DUph5WdLnVSFuks0CIQDdfp1OtbwovLGTeac91+eaXWVez2y3KuVy2Esw
    \\YqhiQA==
;
const cannot_sign =
    \\MIIBNDCB2qADAgECAgEEMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBHJvb3QwIBcNMjYwMTAxMDAwMDAwWhgPMjEwMDAxMDEw
    \\MDAwMDBaMBExDzANBgNVBAMMBmlzc3VlcjBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABEgTbH2id7GI6ZhE53C9uAygpTaG
    \\hSndC5qo2mYmB6GeIh36rADheh9+qApukS6gkY5vyq7750v5w6kOWOjouoKjIzAhMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0P
    \\AQH/BAQDAgeAMAoGCCqGSM49BAMCA0kAMEYCIQCO4Hnl/mCdhFwtlE/9wVcx1RylM9jg2FXh4+Vts6qEzQIhANTFWVbP42l3
    \\piU/spwJM0l23JebP5H0cjeC05cCtmhL
;
const unmarked =
    \\MIIBITCByaADAgECAgEFMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBHJvb3QwIBcNMjYwMTAxMDAwMDAwWhgPMjEwMDAxMDEw
    \\MDAwMDBaMBExDzANBgNVBAMMBmlzc3VlcjBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABEgTbH2id7GI6ZhE53C9uAygpTaG
    \\hSndC5qo2mYmB6GeIh36rADheh9+qApukS6gkY5vyq7750v5w6kOWOjouoKjEjAQMA4GA1UdDwEB/wQEAwICBDAKBggqhkjO
    \\PQQDAgNHADBEAiBzTpNNXvbnbUk5f5qFP7WmmnjCUhmU5gSDcWeBsDvGfAIgXTkPb8tTVCzkDCqSygDdYlWxXFj5tJRsWSD/
    \\A2AY5so=
;
const leaf =
    \\MIIBLjCB1KADAgECAgEGMAoGCCqGSM49BAMCMBExDzANBgNVBAMMBmlzc3VlcjAgFw0yNjAxMDEwMDAwMDBaGA8yMTAwMDEw
    \\MTAwMDAwMFowFDESMBAGA1UEAwwJbG9jYWxob3N0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAESBNsfaJ3sYjpmETncL24
    \\DKClNoaFKd0LmqjaZiYHoZ4iHfqsAOF6H36oCm6RLqCRjm/KrvvnS/nDqQ5Y6Oi6gqMYMBYwFAYDVR0RBA0wC4IJbG9jYWxo
    \\b3N0MAoGCCqGSM49BAMCA0kAMEYCIQCACI8SL20tAG8lcX8G1D/hB9HM2U8Efsno90Fb/oeD8AIhAJC9LBt0JzOZKV2QDO8v
    \\waid36taUct+HO4i1MJVFw/I
;
const signing_key = "0560b31809b3b6fe0827322c7f922ae21bcc41414e0d4757d1ead6251162bfae";

const now: std.Io.Timestamp = .fromNanoseconds(1_800_000_000 * std.time.ns_per_s);

fn decode(gpa: std.mem.Allocator, encoded: []const u8) ![]u8 {
    const buf = try gpa.alloc(u8, encoded.len);
    errdefer gpa.free(buf);
    return gpa.realloc(buf, try std.base64.standard.decoderWithIgnore("\n").decode(buf, encoded));
}

fn writeHandshake(w: *std.Io.Writer, kind: tls.HandshakeType, body: []const u8) !void {
    try w.writeByte(@backingInt(tls.ContentType.handshake));
    try w.writeInt(u16, @backingInt(tls.ProtocolVersion.tls_1_2), .big);
    try w.writeInt(u16, @intCast(body.len + 4), .big);
    try w.writeByte(@backingInt(kind));
    try w.writeInt(u24, @intCast(body.len), .big);
    try w.writeAll(body);
}

fn writeServerHello(w: *std.Io.Writer, random: [32]u8) !void {
    const no_session: [1]u8 = .{0};
    const no_compression: [1]u8 = .{0};
    try writeHandshake(w, .server_hello, &(tls.int(u16, @backingInt(tls.ProtocolVersion.tls_1_2)) ++ random ++ no_session ++
        tls.int(u16, @backingInt(tls.CipherSuite.ECDHE_RSA_WITH_AES_128_GCM_SHA256)) ++ no_compression ++ tls.int(u16, 0)));
}

fn writeCertificates(w: *std.Io.Writer, arena: std.mem.Allocator, chain: []const []const u8) !void {
    var list: std.Io.Writer.Allocating = .init(arena);
    for (chain) |encoded| {
        const der = try decode(arena, encoded);
        try list.writer.writeInt(u24, @intCast(der.len), .big);
        try list.writer.writeAll(der);
    }
    var body: std.Io.Writer.Allocating = .init(arena);
    try body.writer.writeInt(u24, @intCast(list.written().len), .big);
    try body.writer.writeAll(list.written());
    try writeHandshake(w, .certificate, body.written());
}

fn trust(gpa: std.mem.Allocator, encoded: []const u8) !std.crypto.Certificate.Bundle {
    var bundle: std.crypto.Certificate.Bundle = .empty;
    errdefer bundle.deinit(gpa);
    const der = try decode(gpa, encoded);
    defer gpa.free(der);
    try bundle.bytes.appendSlice(gpa, der);
    try bundle.parseCert(gpa, 0, now.toSeconds());
    return bundle;
}

/// The server stops after its certificates, so a trusted chain ends in `error.TlsConnectionTruncated`.
fn connect(trusted: []const u8, chain: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var bundle = try trust(arena, trusted);
    var server: std.Io.Writer.Allocating = .init(arena);
    try writeServerHello(&server.writer, @splat(0x11));
    try writeCertificates(&server.writer, arena, chain);

    const input = try arena.alloc(u8, TlsClient.min_buffer_len);
    @memcpy(input[0..server.written().len], server.written());
    var reader: std.Io.Reader = .fixed(input);
    reader.end = server.written().len;
    var output: std.Io.Writer = .fixed(try arena.alloc(u8, TlsClient.min_buffer_len));
    var lock: std.Io.RwLock = .init;
    const entropy: [TlsClient.Options.entropy_len]u8 = @splat(0x22);
    _ = try TlsClient.init(&reader, &output, .{
        .host = .{ .explicit = "localhost" },
        .ca = .{ .bundle = .{ .gpa = arena, .io = t.io, .lock = &lock, .bundle = &bundle } },
        .read_buffer = try arena.alloc(u8, TlsClient.min_buffer_len),
        .write_buffer = try arena.alloc(u8, TlsClient.min_buffer_len),
        .entropy = &entropy,
        .realtime_now = now,
    });
}

test "a chain of certificate authorities is trusted" {
    try t.expectError(error.TlsConnectionTruncated, connect(root, &.{ leaf, ca }));
    try t.expectError(error.TlsConnectionTruncated, connect(root_v1, &.{ leaf, ca }));
}

test "a certificate that is not an authority cannot issue another" {
    for ([_][]const u8{ not_ca, cannot_sign, unmarked }) |issuer| {
        try t.expectError(error.CertificateIssuerNotCa, connect(root, &.{ leaf, issuer }));
        try t.expectError(error.CertificateIssuerNotCa, connect(issuer, &.{leaf}));
    }
}

test "an authority cannot exceed its path length" {
    try t.expectError(error.CertificatePathLengthExceeded, connect(root_limited, &.{ leaf, ca }));
}

test "a trusted self-signed server certificate need not be an authority" {
    try t.expectError(error.TlsConnectionTruncated, connect(pinned, &.{pinned}));
}

/// Returns whether the client went on to exchange keys, so whether it trusted `chain`.
fn exchangesKeys(listener: *std.Io.net.Server, chain: []const []const u8) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var reader = stream.reader(t.io, try arena.alloc(u8, 4096));
    var writer = stream.writer(t.io, try arena.alloc(u8, 4096));

    const record_header = try reader.interface.takeArray(tls.record_header_len);
    const hello = try reader.interface.take(std.mem.readInt(u16, record_header[3..5], .big));
    const client_random = hello[6..38];
    const server_random: [32]u8 = @splat(0x11);
    const named_curve: [1]u8 = .{3};
    const key: [32]u8 = @splat(0x09);
    const params = named_curve ++ tls.int(u16, @backingInt(tls.NamedGroup.x25519)) ++ [1]u8{key.len} ++ key;

    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    var secret: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&secret, signing_key);
    const pair = try Ecdsa.KeyPair.fromSecretKey(try .fromBytes(secret));
    const signature = try pair.sign(try std.mem.concat(arena, u8, &.{ client_random, &server_random, &params }), null);
    var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const der = signature.toDer(&der_buf);

    const out = &writer.interface;
    try writeServerHello(out, server_random);
    try writeCertificates(out, arena, chain);
    try writeHandshake(out, .server_key_exchange, try std.mem.concat(arena, u8, &.{ &params, &tls.int(u16, @backingInt(tls.SignatureScheme.ecdsa_secp256r1_sha256)), &tls.int(u16, @intCast(der.len)), der }));
    try writeHandshake(out, .server_hello_done, "");
    try out.flush();
    const reply = reader.interface.takeByte() catch return false;
    return reply == @backingInt(tls.ContentType.handshake);
}

test "the HTTP client refuses a certificate that is not issued by an authority" {
    for ([_]struct { issuer: []const u8, trusted: bool }{
        .{ .issuer = ca, .trusted = true },
        .{ .issuer = not_ca, .trusted = false },
    }) |case| {
        var listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(t.io, .{});
        defer listener.deinit(t.io);
        var server = try t.io.concurrent(exchangesKeys, .{ &listener, &.{ leaf, case.issuer } });
        defer _ = server.cancel(t.io) catch {};
        var client: HttpClient = .{ .allocator = t.allocator, .io = t.io, .now = now, .ca_bundle = try trust(t.allocator, root) };
        defer client.deinit();
        try t.expectError(error.TlsInitializationFailed, client.connectTcpOptions(.{
            .host = try .init("127.0.0.1"),
            .port = listener.socket.address.getPort(),
            .protocol = .tls,
            .proxied_host = try .init("localhost"),
        }));
        try t.expectEqual(case.trusted, try server.await(t.io));
    }
}
