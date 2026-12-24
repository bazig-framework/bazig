const std = @import("std");
const Writer = std.Io.Writer;
const escape = @import("forms.zig").escape;

pub const max_depth = 32;

const Attrs = enum { none, link, image };
const Element = struct { name: []const u8, block: bool = false, void: bool = false, attrs: Attrs = .none };

const allowed = [_]Element{
    .{ .name = "p", .block = true },
    .{ .name = "br", .block = true, .void = true },
    .{ .name = "h2", .block = true },
    .{ .name = "h3", .block = true },
    .{ .name = "h4", .block = true },
    .{ .name = "strong" },
    .{ .name = "b" },
    .{ .name = "em" },
    .{ .name = "i" },
    .{ .name = "u" },
    .{ .name = "s" },
    .{ .name = "code" },
    .{ .name = "blockquote", .block = true },
    .{ .name = "ul", .block = true },
    .{ .name = "ol", .block = true },
    .{ .name = "li", .block = true },
    .{ .name = "pre", .block = true },
    .{ .name = "hr", .block = true, .void = true },
    .{ .name = "figure", .block = true },
    .{ .name = "figcaption", .block = true },
    .{ .name = "a", .attrs = .link },
    .{ .name = "img", .void = true, .attrs = .image },
};

const dropped = [_][]const u8{ "script", "style", "iframe", "object", "embed", "noscript", "template", "textarea", "title", "xmp", "noembed", "noframes", "svg", "math", "select" };

/// Nothing is allocated.
pub fn sanitize(out: *Writer, text: ?*Writer, input: []const u8) Writer.Error!void {
    var s: Sanitizer = .{ .out = out, .text = text };
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] != '<') {
            const end = std.mem.findScalarPos(u8, input, i, '<') orelse input.len;
            try s.emitText(input[i..end]);
            i = end;
            continue;
        }
        const next = if (i + 1 < input.len) input[i + 1] else 0;
        if (next == '!') {
            if (std.mem.startsWith(u8, input[i..], "<!--")) {
                i = if (std.mem.findPos(u8, input, i + 4, "-->")) |end| end + 3 else input.len;
            } else i = skipPast(input, i, '>');
        } else if (next == '?') {
            i = skipPast(input, i, '>');
        } else if (next == '/') {
            if (i + 2 >= input.len or !std.ascii.isAlphabetic(input[i + 2])) {
                i = skipPast(input, i, '>');
                continue;
            }
            const tag = parseTag(input, i + 2) orelse return s.finish();
            try s.endTag(tag.name);
            i = tag.end;
        } else if (std.ascii.isAlphabetic(next)) {
            const tag = parseTag(input, i + 1) orelse return s.finish();
            i = tag.end;
            var lower: [16]u8 = undefined;
            const name = lowerName(&lower, tag.name);
            if (isDropped(name)) {
                i = skipRawText(input, i, name);
            } else try s.startTag(name, tag);
        } else {
            try s.emitText("<");
            i += 1;
        }
    }
    try s.finish();
}

fn skipPast(input: []const u8, from: usize, c: u8) usize {
    return if (std.mem.findScalarPos(u8, input, from, c)) |end| end + 1 else input.len;
}

fn lowerName(buffer: *[16]u8, name: []const u8) []const u8 {
    if (name.len > buffer.len) return "";
    return std.ascii.lowerString(buffer, name);
}

fn isDropped(name: []const u8) bool {
    for (dropped) |raw| if (std.mem.eql(u8, raw, name)) return true;
    return false;
}

fn find(name: []const u8) ?usize {
    for (allowed, 0..) |element, index| if (std.mem.eql(u8, element.name, name)) return index;
    return null;
}

fn skipRawText(input: []const u8, from: usize, name: []const u8) usize {
    var pos = from;
    while (std.mem.findPos(u8, input, pos, "</")) |start| {
        const after = start + 2 + name.len;
        if (after <= input.len and std.ascii.eqlIgnoreCase(input[start + 2 .. after], name) and
            (after == input.len or std.mem.findScalar(u8, " \t\n\r\x0c/>", input[after]) != null))
            return skipPast(input, after, '>');
        pos = start + 2;
    }
    return input.len;
}

const Attribute = struct { name: []const u8, value: ?[]const u8 };

const Tag = struct {
    name: []const u8,
    attrs: []const u8,
    end: usize,

    fn iterator(tag: Tag) AttributeIterator {
        return .{ .src = tag.attrs };
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

fn parseTag(input: []const u8, start: usize) ?Tag {
    var j = start;
    while (j < input.len and !isSpace(input[j]) and input[j] != '/' and input[j] != '>') j += 1;
    const name = input[start..j];
    const attrs_start = j;
    while (true) {
        while (j < input.len and (isSpace(input[j]) or input[j] == '/')) j += 1;
        if (j >= input.len) return null;
        if (input[j] == '>') return .{ .name = name, .attrs = input[attrs_start..j], .end = j + 1 };
        j += 1;
        while (j < input.len and !isSpace(input[j]) and input[j] != '/' and input[j] != '>' and input[j] != '=') j += 1;
        while (j < input.len and isSpace(input[j])) j += 1;
        if (j < input.len and input[j] == '=') {
            j += 1;
            while (j < input.len and isSpace(input[j])) j += 1;
            if (j >= input.len) return null;
            if (input[j] == '"' or input[j] == '\'') {
                j = (std.mem.findScalarPos(u8, input, j + 1, input[j]) orelse return null) + 1;
            } else {
                while (j < input.len and !isSpace(input[j]) and input[j] != '>') j += 1;
            }
        }
    }
}

const AttributeIterator = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(it: *AttributeIterator) ?Attribute {
        const s = it.src;
        var j = it.pos;
        while (j < s.len and (isSpace(s[j]) or s[j] == '/')) j += 1;
        if (j >= s.len) return null;
        const name_start = j;
        j += 1;
        while (j < s.len and !isSpace(s[j]) and s[j] != '/' and s[j] != '=') j += 1;
        const name = s[name_start..j];
        while (j < s.len and isSpace(s[j])) j += 1;
        var value: ?[]const u8 = null;
        if (j < s.len and s[j] == '=') {
            j += 1;
            while (j < s.len and isSpace(s[j])) j += 1;
            if (j < s.len and (s[j] == '"' or s[j] == '\'')) {
                const close = std.mem.findScalarPos(u8, s, j + 1, s[j]) orelse s.len;
                value = s[j + 1 .. close];
                j = @min(close + 1, s.len);
            } else {
                const start = j;
                while (j < s.len and !isSpace(s[j])) j += 1;
                value = s[start..j];
            }
        }
        it.pos = j;
        return .{ .name = name, .value = value };
    }
};

const Reference = struct { cp: u21, len: usize };

const named = [_]struct { []const u8, u21 }{
    .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", 0xa0 },
};

fn reference(s: []const u8) ?Reference {
    if (s.len < 3) return null;
    if (s[1] == '#') {
        const hex = s[2] == 'x' or s[2] == 'X';
        var j: usize = if (hex) 3 else 2;
        const digits_start = j;
        var value: u32 = 0;
        while (j < s.len) : (j += 1) {
            const digit = std.fmt.charToDigit(s[j], if (hex) 16 else 10) catch break;
            value = @min(value *| (if (hex) @as(u32, 16) else 10) +| digit, 0x110000);
        }
        if (j == digits_start) return null;
        if (j < s.len and s[j] == ';') j += 1;
        const valid = value != 0 and value < 0x110000 and !(value >= 0xd800 and value <= 0xdfff);
        return .{ .cp = if (valid) @intCast(value) else 0xfffd, .len = j };
    }
    var j: usize = 1;
    while (j < s.len and std.ascii.isAlphanumeric(s[j])) j += 1;
    if (j == 1 or j >= s.len or s[j] != ';') return null;
    for (named) |entry| if (std.mem.eql(u8, entry[0], s[1..j])) return .{ .cp = entry[1], .len = j + 1 };
    return null;
}

fn unknownNamedReference(s: []const u8) bool {
    var j: usize = 1;
    while (j < s.len and std.ascii.isAlphanumeric(s[j])) j += 1;
    return j > 1 and j < s.len and s[j] == ';';
}

fn isDimension(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 4) return false;
    for (raw) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn isControl(cp: u21) bool {
    return (cp < 0x20 and cp != '\t' and cp != '\n' and cp != '\r') or cp == 0x7f;
}

/// Null when the result would not fit or, for URLs, when an unknown named reference appears.
fn decode(buffer: []u8, raw: []const u8, strict: bool) ?[]u8 {
    var n: usize = 0;
    var k: usize = 0;
    while (k < raw.len) {
        if (raw[k] == '&') {
            if (reference(raw[k..])) |ref| {
                if (n + 4 > buffer.len) return null;
                n += std.unicode.utf8Encode(ref.cp, buffer[n..][0..4]) catch unreachable;
                k += ref.len;
                continue;
            }
            if (strict and unknownNamedReference(raw[k..])) return null;
        }
        if (n >= buffer.len) return null;
        buffer[n] = raw[k];
        n += 1;
        k += 1;
    }
    return buffer[0..n];
}

fn safeUrl(buffer: []u8, value: []const u8, link: bool) ?[]const u8 {
    const decoded = decode(buffer, value, true) orelse return null;
    var n: usize = 0;
    for (decoded) |c| if (c != '\t' and c != '\n' and c != '\r') {
        decoded[n] = c;
        n += 1;
    };
    var url = decoded[0..n];
    while (url.len > 0 and url[0] <= 0x20) url = url[1..];
    while (url.len > 0 and url[url.len - 1] <= 0x20) url = url[0 .. url.len - 1];
    if (url.len == 0) return null;
    for (url) |c| if (c < 0x20 or c == 0x7f) return null;
    const first = std.mem.findAny(u8, url, ":/?#") orelse return url;
    if (url[first] != ':') return url;
    const scheme = url[0..first];
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) return url;
    if (link and std.ascii.eqlIgnoreCase(scheme, "mailto")) return url;
    return null;
}

const Sanitizer = struct {
    out: *Writer,
    text: ?*Writer,
    stack: [max_depth]usize = undefined,
    depth: usize = 0,
    wrote_text: bool = false,
    space: bool = false,

    fn emitText(s: *Sanitizer, raw: []const u8) Writer.Error!void {
        var start: usize = 0;
        var k: usize = 0;
        while (k < raw.len) {
            const c = raw[k];
            if (c == '&') {
                try s.chunk(raw[start..k]);
                if (reference(raw[k..])) |ref| {
                    if (!isControl(ref.cp)) {
                        var buffer: [4]u8 = undefined;
                        try s.chunk(buffer[0 .. std.unicode.utf8Encode(ref.cp, &buffer) catch unreachable]);
                    }
                    k += ref.len;
                } else {
                    try s.chunk("&");
                    k += 1;
                }
                start = k;
            } else if (isControl(c)) {
                try s.chunk(raw[start..k]);
                k += 1;
                start = k;
            } else k += 1;
        }
        try s.chunk(raw[start..]);
    }

    fn chunk(s: *Sanitizer, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        try s.out.print("{f}", .{escape(bytes)});
        const text = s.text orelse return;
        for (bytes) |c| {
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                s.space = true;
                continue;
            }
            if (s.space and s.wrote_text) try text.writeByte(' ');
            s.space = false;
            s.wrote_text = true;
            try text.writeByte(c);
        }
    }

    fn startTag(s: *Sanitizer, name: []const u8, tag: Tag) Writer.Error!void {
        const index = find(name) orelse return;
        const element = allowed[index];
        if ((std.mem.eql(u8, name, "li") or std.mem.eql(u8, name, "p")) and s.depth > 0 and s.stack[s.depth - 1] == index)
            try s.pop();
        if (!element.void and s.depth == max_depth) return;
        if (element.block) s.space = true;
        try s.out.print("<{s}", .{element.name});
        try s.attributes(element.attrs, tag);
        try s.out.writeByte('>');
        if (!element.void) {
            s.stack[s.depth] = index;
            s.depth += 1;
        }
    }

    fn attributes(s: *Sanitizer, kind: Attrs, tag: Tag) Writer.Error!void {
        if (kind == .none) return;
        const names: []const []const u8 = switch (kind) {
            .none => unreachable,
            .link => &.{ "href", "title" },
            .image => &.{ "src", "alt", "title", "width", "height" },
        };
        var seen: u8 = 0;
        var it = tag.iterator();
        while (it.next()) |attr| {
            var lower: [16]u8 = undefined;
            const name = lowerName(&lower, attr.name);
            const slot = for (names, 0..) |candidate, n| {
                if (std.mem.eql(u8, candidate, name)) break n;
            } else continue;
            const bit = @as(u8, 1) << @intCast(slot);
            if (seen & bit != 0) continue;
            seen |= bit;
            const raw = attr.value orelse continue;
            var buffer: [2048]u8 = undefined;
            const value = if (std.mem.eql(u8, name, "href") or std.mem.eql(u8, name, "src"))
                safeUrl(&buffer, raw, kind == .link) orelse continue
            else if (std.mem.eql(u8, name, "width") or std.mem.eql(u8, name, "height"))
                (if (isDimension(raw)) raw else continue)
            else
                decode(&buffer, raw, false) orelse continue;
            try s.out.print(" {s}=\"", .{name});
            var start: usize = 0;
            for (value, 0..) |c, n| if (isControl(c)) {
                try s.out.print("{f}", .{escape(value[start..n])});
                start = n + 1;
            };
            try s.out.print("{f}\"", .{escape(value[start..])});
        }
    }

    fn endTag(s: *Sanitizer, raw_name: []const u8) Writer.Error!void {
        var lower: [16]u8 = undefined;
        const index = find(lowerName(&lower, raw_name)) orelse return;
        var k = s.depth;
        while (k > 0) {
            k -= 1;
            if (s.stack[k] != index) continue;
            while (s.depth > k) try s.pop();
            return;
        }
    }

    fn pop(s: *Sanitizer) Writer.Error!void {
        s.depth -= 1;
        const element = allowed[s.stack[s.depth]];
        if (element.block) s.space = true;
        try s.out.print("</{s}>", .{element.name});
    }

    fn finish(s: *Sanitizer) Writer.Error!void {
        while (s.depth > 0) try s.pop();
    }
};
