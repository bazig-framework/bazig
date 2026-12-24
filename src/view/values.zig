//! Contextual output borrows each input for the call. Helpers returning TrustedHtml
//! borrow their caller's storage, which must stay unchanged through rendering.
const std = @import("std");
const bazig = @import("bazig");
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const TrustedHtml = struct { bytes: Bytes };

pub fn trusted(bytes: Bytes) TrustedHtml {
    return .{ .bytes = bytes };
}

/// Exhaustion returns WriteFailed.
pub fn sanitize(buffer: []u8, input: Bytes) Writer.Error!TrustedHtml {
    var out = Writer.fixed(buffer);
    try bazig.html.sanitize(&out, null, input);
    return trusted(out.buffered());
}

/// The result borrows a suffix of buffer. Keep buffer separate from value. Exhaustion returns
/// WriteFailed.
pub fn json(buffer: []u8, value: anytype) Writer.Error!TrustedHtml {
    var out = Writer.fixed(buffer);
    try std.json.Stringify.value(value, .{ .escape_unicode = true }, &out);
    var read = out.buffered().len;
    var pos = buffer.len;
    while (read > 0) {
        read -= 1;
        const escaped: Bytes = switch (buffer[read]) {
            '<' => "\\u003c",
            '>' => "\\u003e",
            '&' => "\\u0026",
            '\'' => "\\u0027",
            else => {
                pos -= 1;
                buffer[pos] = buffer[read];
                continue;
            },
        };
        if (pos - read < escaped.len) return error.WriteFailed;
        pos -= escaped.len;
        @memcpy(buffer[pos..][0..escaped.len], escaped);
    }
    return trusted(buffer[pos..]);
}

/// TrustedHtml bypasses escaping only in HTML text.
pub fn write(out: *Writer, value: anytype, comptime loc: Bytes) Writer.Error!void {
    if (@TypeOf(value) == TrustedHtml) return out.writeAll(value.bytes);
    return attribute(out, value, loc);
}

/// Format scalars and escape text in either kind of quoted attribute.
pub fn attribute(out: *Writer, value: anytype, comptime loc: Bytes) Writer.Error!void {
    // Lazy text such as a translation escapes itself while writing.
    if (@typeInfo(@TypeOf(value)) == .@"struct" and @hasDecl(@TypeOf(value), "writeEscaped")) return value.writeEscaped(out);
    switch (@typeInfo(@TypeOf(value))) {
        .int, .comptime_int, .float, .comptime_float => return out.print("{d}", .{value}),
        .bool => return out.writeAll(if (value) "true" else "false"),
        else => return bazig.escape(text(&value, loc, "text, number or boolean")).format(out),
    }
}

fn text(ptr: anytype, comptime loc: Bytes, comptime expected: Bytes) Bytes {
    const T = @TypeOf(ptr.*);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return ptr.*;
            if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8)
                return ptr.*;
        },
        .array => |a| if (a.child == u8) return ptr,
        else => {},
    }
    @compileError(loc ++ ": expected " ++ expected ++ ", got " ++ @typeName(T));
}

const UrlError = error{ InvalidUrl, WriteFailed };

/// Accept an entire relative or HTTP(S) URL. Never interpolate a URL fragment.
pub fn url(out: *Writer, value: anytype, comptime loc: Bytes) UrlError!void {
    return writeUrl(out, text(&value, loc, "URL text"), false);
}

/// Script sources and linked assets must use a root-relative path.
pub fn assetUrl(out: *Writer, value: anytype, comptime loc: Bytes) UrlError!void {
    return writeUrl(out, text(&value, loc, "asset URL text"), true);
}

fn writeUrl(out: *Writer, bytes: Bytes, asset: bool) UrlError!void {
    if (bytes.len == 0 or std.mem.startsWith(u8, bytes, "//")) return error.InvalidUrl;
    if (asset and bytes[0] != '/') return error.InvalidUrl;
    for (bytes) |c| if (c <= ' ' or c == 0x7f or c == '\\') return error.InvalidUrl;
    if (std.mem.findAny(u8, bytes, ":/?#")) |i| {
        if (bytes[i] == ':') {
            const scheme = bytes[0..i];
            if (!std.ascii.eqlIgnoreCase(scheme, "https") and !std.ascii.eqlIgnoreCase(scheme, "http")) return error.InvalidUrl;
            const uri = std.Uri.parseAfterScheme(scheme, bytes[i + 1 ..]) catch return error.InvalidUrl;
            if (uri.host == null or uri.user != null) return error.InvalidUrl;
        }
    }
    try bazig.escape(bytes).format(out);
}
