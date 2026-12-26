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
            const rest = bytes[i + 1 ..];
            if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "http")) {
                const uri = std.Uri.parseAfterScheme(scheme, rest) catch return error.InvalidUrl;
                if (uri.host == null or uri.user != null) return error.InvalidUrl;
            } else if (!asset and (std.ascii.eqlIgnoreCase(scheme, "tel") or std.ascii.eqlIgnoreCase(scheme, "mailto"))) {
                if (rest.len == 0) return error.InvalidUrl;
            } else return error.InvalidUrl;
        }
    }
    try bazig.escape(bytes).format(out);
}

/// Percent-encode a single path or query segment inside a fixed root-relative URL prefix.
pub fn urlSegment(out: *Writer, value: anytype, comptime loc: Bytes) Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int, .comptime_int => return out.print("{d}", .{value}),
        else => {},
    }
    const bytes = text(&value, loc, "URL segment text or integer");
    for (bytes) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.writeByte(c);
        } else {
            const hex = "0123456789ABCDEF";
            try out.writeAll(&.{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
}

/// `urlSegment` for a value directly after a leading `/` with more text behind it. An empty value
/// returns `error.InvalidUrl`, because `//` would start a host name.
pub fn rootSegment(out: *Writer, value: anytype, comptime loc: Bytes) UrlError!void {
    switch (@typeInfo(@TypeOf(value))) {
        .int, .comptime_int => {},
        else => if (text(&value, loc, "URL segment text or integer").len == 0) return error.InvalidUrl,
    }
    try urlSegment(out, value, loc);
}

fn validHttpOrRelativeUrl(bytes: Bytes) bool {
    if (bytes.len == 0 or std.mem.startsWith(u8, bytes, "//")) return false;
    for (bytes) |c| if (c <= ' ' or c == 0x7f or c == '\\') return false;
    if (std.mem.findAny(u8, bytes, ":/?#")) |i| {
        if (bytes[i] == ':') {
            const scheme = bytes[0..i];
            if (!std.ascii.eqlIgnoreCase(scheme, "https") and !std.ascii.eqlIgnoreCase(scheme, "http")) return false;
            const uri = std.Uri.parseAfterScheme(scheme, bytes[i + 1 ..]) catch return false;
            if (uri.host == null or uri.user != null) return false;
        }
    }
    return true;
}

fn validSrcsetDescriptor(desc: Bytes) bool {
    if (desc.len < 2) return false;
    const suffix = desc[desc.len - 1];
    const num = desc[0 .. desc.len - 1];
    if (suffix == 'w') {
        if (num[0] == '0') return false;
        for (num) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    if (suffix == 'x') {
        var dots: usize = 0;
        var digits: usize = 0;
        var nonzero = false;
        for (num) |c| {
            if (c == '.') {
                dots += 1;
                if (dots > 1) return false;
            } else if (std.ascii.isDigit(c)) {
                digits += 1;
                if (c != '0') nonzero = true;
            } else return false;
        }
        return digits > 0 and nonzero and num[0] != '.' and num[num.len - 1] != '.';
    }
    return false;
}

/// Validate a comma-separated `srcset` attribute (URL + optional width/density descriptor) before
/// writing any bytes.
pub fn srcset(out: *Writer, value: anytype, comptime loc: Bytes) UrlError!void {
    const raw = text(&value, loc, "srcset text");
    if (raw.len == 0) return error.InvalidUrl;
    // Validate every candidate before writing so InvalidUrl emits nothing.
    var check = std.mem.splitScalar(u8, raw, ',');
    var count: usize = 0;
    while (check.next()) |part| {
        const item = std.mem.trim(u8, part, " \t\n\r");
        if (item.len == 0) return error.InvalidUrl;
        var tokens = std.mem.tokenizeAny(u8, item, " \t\n\r");
        const candidate = tokens.next() orelse return error.InvalidUrl;
        if (!validHttpOrRelativeUrl(candidate)) return error.InvalidUrl;
        if (tokens.next()) |desc| {
            if (!validSrcsetDescriptor(desc)) return error.InvalidUrl;
            if (tokens.next() != null) return error.InvalidUrl;
        }
        count += 1;
    }
    if (count == 0) return error.InvalidUrl;
    var write_it = std.mem.splitScalar(u8, raw, ',');
    var i: usize = 0;
    while (write_it.next()) |part| : (i += 1) {
        if (i != 0) try out.writeAll(", ");
        const item = std.mem.trim(u8, part, " \t\n\r");
        var tokens = std.mem.tokenizeAny(u8, item, " \t\n\r");
        const candidate = tokens.next().?;
        try bazig.escape(candidate).format(out);
        if (tokens.next()) |desc| {
            try out.writeByte(' ');
            try out.writeAll(desc);
        }
    }
}

pub const Alternate = struct {
    lang: Bytes,
    href: Bytes,
};

/// Escaped document `<head>` metadata: title, description, Open Graph, Twitter Card, canonical and
/// language alternates. All URLs are validated before writing.
pub const Head = struct {
    title: ?Bytes = null,
    description: ?Bytes = null,
    canonical: ?Bytes = null,
    image: ?Bytes = null,
    url: ?Bytes = null,
    site_name: ?Bytes = null,
    og_type: ?Bytes = null,
    twitter_card: ?Bytes = null,
    alternates: []const Alternate = &.{},

    pub fn render(h: Head, out: *Writer) UrlError!void {
        for ([_]?Bytes{ h.canonical, h.image, h.url }) |maybe| {
            if (maybe) |u| if (!validHttpOrRelativeUrl(u)) return error.InvalidUrl;
        }
        for (h.alternates) |alt| {
            if (!validHttpOrRelativeUrl(alt.href)) return error.InvalidUrl;
        }
        if (h.title) |v| {
            try out.print("<title>{f}</title>", .{bazig.escape(v)});
            try out.print("<meta property=\"og:title\" content=\"{f}\">", .{bazig.escape(v)});
        }
        if (h.description) |v| {
            try out.print("<meta name=\"description\" content=\"{f}\">", .{bazig.escape(v)});
            try out.print("<meta property=\"og:description\" content=\"{f}\">", .{bazig.escape(v)});
        }
        if (h.og_type) |v| try out.print("<meta property=\"og:type\" content=\"{f}\">", .{bazig.escape(v)});
        if (h.site_name) |v| try out.print("<meta property=\"og:site_name\" content=\"{f}\">", .{bazig.escape(v)});
        if (h.url) |v| try out.print("<meta property=\"og:url\" content=\"{f}\">", .{bazig.escape(v)});
        if (h.image) |v| try out.print("<meta property=\"og:image\" content=\"{f}\">", .{bazig.escape(v)});
        if (h.twitter_card) |v| try out.print("<meta name=\"twitter:card\" content=\"{f}\">", .{bazig.escape(v)});
        if (h.canonical) |v| try out.print("<link rel=\"canonical\" href=\"{f}\">", .{bazig.escape(v)});
        for (h.alternates) |alt| {
            try out.print("<link rel=\"alternate\" hreflang=\"{f}\" href=\"{f}\">", .{ bazig.escape(alt.lang), bazig.escape(alt.href) });
        }
    }
};

const StyleError = error{ InvalidStyle, WriteFailed };

/// Format a finite integer or floating-point number for a validated `style` attribute.
pub fn styleNumber(out: *Writer, value: anytype, comptime loc: Bytes) StyleError!void {
    switch (@typeInfo(@TypeOf(value))) {
        .int, .comptime_int => return out.print("{d}", .{value}),
        .float, .comptime_float => {
            if (!std.math.isFinite(value)) return error.InvalidStyle;
            return out.print("{d}", .{value});
        },
        else => @compileError(loc ++ ": expected number for style attribute, got " ++ @typeName(@TypeOf(value))),
    }
}

pub const ImageVariant = struct {
    url: Bytes,
    width: u32,
};

/// Escaped responsive `<img>` tag with validated `src`, `srcset`, `sizes`, `width`, `height`,
/// `loading` and `decoding`. All URLs and widths are validated before writing any bytes.
pub const Image = struct {
    src: Bytes,
    alt: Bytes = "",
    variants: []const ImageVariant = &.{},
    sizes: ?Bytes = null,
    width: ?u32 = null,
    height: ?u32 = null,
    class: ?Bytes = null,
    loading: Loading = .lazy,
    decoding: Decoding = .async,

    pub const Loading = enum { lazy, eager, none };
    pub const Decoding = enum { async, sync, auto, none };

    pub fn render(img: Image, out: *Writer) UrlError!void {
        if (!validHttpOrRelativeUrl(img.src)) return error.InvalidUrl;
        for (img.variants) |v| {
            if (v.width == 0 or !validHttpOrRelativeUrl(v.url)) return error.InvalidUrl;
        }
        try out.print("<img src=\"{f}\" alt=\"{f}\"", .{ bazig.escape(img.src), bazig.escape(img.alt) });
        if (img.variants.len > 0) {
            try out.writeAll(" srcset=\"");
            for (img.variants, 0..) |v, i| {
                if (i != 0) try out.writeAll(", ");
                try out.print("{f} {d}w", .{ bazig.escape(v.url), v.width });
            }
            try out.writeByte('"');
        }
        if (img.sizes) |s| try out.print(" sizes=\"{f}\"", .{bazig.escape(s)});
        if (img.width) |w| try out.print(" width=\"{d}\"", .{w});
        if (img.height) |h| try out.print(" height=\"{d}\"", .{h});
        if (img.class) |c| try out.print(" class=\"{f}\"", .{bazig.escape(c)});
        if (img.loading != .none) try out.print(" loading=\"{s}\"", .{@tagName(img.loading)});
        if (img.decoding != .none) try out.print(" decoding=\"{s}\"", .{@tagName(img.decoding)});
        try out.writeByte('>');
    }
};
