//! Built-in HTTP response compression (pure-Zig gzip via `std.compress.flate`, plus optional
//! Linux system Brotli when built with `-Dbrotli=system`).
const std = @import("std");
const flate = std.compress.flate;

pub const brotli_enabled = @import("build_options").brotli;

const brotli = if (brotli_enabled) struct {
    extern "c" fn BrotliEncoderCompress(
        quality: c_int,
        lgwin: c_int,
        mode: c_int,
        input_size: usize,
        input_buffer: [*]const u8,
        encoded_size: *usize,
        encoded_buffer: [*]u8,
    ) c_int;
} else struct {};

pub const Encoding = enum { none, gzip, br };

/// Parse one `Accept-Encoding` header value, honoring RFC 9110 `q`-weights (`0..1000`).
pub fn negotiate(accept_encoding: ?[]const u8) Encoding {
    const raw = accept_encoding orelse return .none;
    var best_br: u16 = 0;
    var best_gzip: u16 = 0;
    scanAcceptValue(raw, &best_br, &best_gzip);
    return pickEncoding(best_br, best_gzip);
}

/// Negotiate across every `Accept-Encoding` header in a raw HTTP request head.
pub fn negotiateHead(head: []const u8) Encoding {
    var best_br: u16 = 0;
    var best_gzip: u16 = 0;
    var it = std.http.HeaderIterator.init(head);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) {
            scanAcceptValue(h.value, &best_br, &best_gzip);
        }
    }
    return pickEncoding(best_br, best_gzip);
}

fn pickEncoding(best_br: u16, best_gzip: u16) Encoding {
    if (best_br == 0 and best_gzip == 0) return .none;
    if (brotli_enabled and best_br >= best_gzip and best_br > 0) return .br;
    if (best_gzip > 0) return .gzip;
    return .none;
}

fn scanAcceptValue(raw: []const u8, best_br: *u16, best_gzip: *u16) void {
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |item| {
        var params = std.mem.splitScalar(u8, item, ';');
        const name = std.mem.trim(u8, params.first(), " \t");
        if (name.len == 0) continue;
        var q: u16 = 1000;
        var invalid = false;
        while (params.next()) |p| {
            const trimmed = std.mem.trim(u8, p, " \t");
            if (trimmed.len >= 2 and (trimmed[0] == 'q' or trimmed[0] == 'Q') and trimmed[1] == '=') {
                q = parseQ(std.mem.trim(u8, trimmed[2..], " \t")) orelse {
                    invalid = true;
                    break;
                };
            }
        }
        if (invalid) continue;
        if (brotli_enabled and std.ascii.eqlIgnoreCase(name, "br")) {
            best_br.* = if (q == 0) 0 else @max(best_br.*, q);
        } else if (std.ascii.eqlIgnoreCase(name, "gzip") or std.ascii.eqlIgnoreCase(name, "x-gzip")) {
            best_gzip.* = if (q == 0) 0 else @max(best_gzip.*, q);
        }
    }
}

fn parseQ(q: []const u8) ?u16 {
    if (q.len == 0) return null;
    if (q[0] == '1') {
        if (q.len == 1) return 1000;
        if (q[1] != '.' or q.len > 5) return null;
        for (q[2..]) |c| if (c != '0') return null;
        return 1000;
    }
    if (q[0] != '0') return null;
    if (q.len == 1) return 0;
    if (q[1] != '.' or q.len > 5) return null;
    var val: u16 = 0;
    var mult: u16 = 100;
    for (q[2..]) |c| {
        if (c < '0' or c > '9') return null;
        val += @as(u16, c - '0') * mult;
        mult /= 10;
    }
    return val;
}

// Reused per worker thread so gzip compression allocates zero heap memory on the hot path.
threadlocal var flate_comp: flate.Compress = undefined;
threadlocal var flate_win: [flate.max_window_len]u8 = undefined;
threadlocal var out_scratch: [128 * 1024]u8 = undefined;

pub const Result = struct {
    bytes: []const u8,
    encoding: Encoding,
    owned: ?[]u8 = null,

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        if (self.owned) |buf| gpa.free(buf);
    }
};

/// Compress `input` with `enc`. Uses the 128 KiB thread-local scratch when the worst-case
/// output bound fits (~113 KiB input) and falls back to `gpa` for larger bodies. The returned
/// slice is valid until the next `encode` call on the same thread or `Result.deinit(gpa)`.
pub fn encode(gpa: std.mem.Allocator, enc: Encoding, input: []const u8) !Result {
    if (enc == .none or input.len == 0 or (enc == .br and !brotli_enabled))
        return .{ .bytes = input, .encoding = .none };
    const bound = input.len + (input.len >> 3) + 128;
    const use_scratch = bound <= out_scratch.len;
    const dest: []u8 = if (use_scratch) out_scratch[0..bound] else try gpa.alloc(u8, bound);
    errdefer if (!use_scratch) gpa.free(dest);

    switch (enc) {
        .none => unreachable,
        .br => {
            if (!brotli_enabled) unreachable;
            var out_len: usize = dest.len;
            // Size the sliding window to the payload so small JSON responses avoid multi-MB
            // per-call ring buffers while keeping full compression ratio.
            const lgwin: c_int = if (input.len <= 16 * 1024) 14 else if (input.len <= 256 * 1024) 18 else 22;
            const ok = brotli.BrotliEncoderCompress(3, lgwin, 1, input.len, input.ptr, &out_len, dest.ptr);
            if (ok != 1) {
                if (!use_scratch) gpa.free(dest);
                return .{ .bytes = input, .encoding = .none };
            }
            return .{
                .bytes = dest[0..out_len],
                .encoding = .br,
                .owned = if (use_scratch) null else dest,
            };
        },
        .gzip => {
            var writer: std.Io.Writer = .fixed(dest);
            flate_comp = try flate.Compress.init(&writer, &flate_win, .gzip, .level_4);
            try flate_comp.writer.writeAll(input);
            try flate_comp.finish();
            return .{
                .bytes = writer.buffered(),
                .encoding = .gzip,
                .owned = if (use_scratch) null else dest,
            };
        },
    }
}
