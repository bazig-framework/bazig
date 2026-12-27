const std = @import("std");
const Writer = std.Io.Writer;
const expr = @import("expression.zig");
const Context = @import("context.zig");
const Error = error{ InvalidTemplate, WriteFailed };

pub const Diagnostic = struct { offset: usize = 0, message: []const u8 = "" };

pub const Location = struct {
    line: usize = 1,
    column: usize = 1,
    excerpt: []const u8 = "",
    offset: usize = 0,

    fn advance(self: *Location, source: []const u8, offset: usize) void {
        for (source[self.offset..offset]) |c| {
            if (c == '\n') {
                self.line += 1;
                self.column = 1;
            } else self.column += 1;
        }
        self.offset = offset;
        const start = offset - @min(60, self.column - 1);
        const window = source[start..][0..@min(160, source.len - start)];
        self.excerpt = window[0 .. std.mem.findAny(u8, window, "\r\n") orelse window.len];
    }
};

/// The excerpt borrows the source.
pub fn locate(source: []const u8, offset: usize) Location {
    var result: Location = .{};
    result.advance(source, offset);
    return result;
}

/// Inputs are borrowed for the call. Diagnostic messages have static lifetime.
pub fn compile(out: *Writer, path: []const u8, source: []const u8, diagnostic: *Diagnostic) Error!void {
    var p: Parser = .{ .out = out, .path = path, .source = source, .diagnostic = diagnostic };
    if (source.len > 1024 * 1024) return p.fail(0, "template exceeds 1 MiB");
    if (path.len > 4096) return p.fail(0, "template path exceeds 4096 bytes");
    try out.writeAll(
        \\const view = @import("bazig_view");
        \\pub fn render(out: *@import("std").Io.Writer, model: anytype) !void {
        \\    return renderFrom(out, model, "");
        \\}
        \\pub fn renderFrom(out: *@import("std").Io.Writer, model: anytype, comptime trace: []const u8) !void {
        \\_ = @TypeOf(trace);
        \\_ = @TypeOf(out);
        \\_ = @TypeOf(model);
        \\
    );
    try p.body(0, 0);
    try out.writeAll("}\n");
}

const Parser = struct {
    out: *Writer,
    path: []const u8,
    source: []const u8,
    diagnostic: *Diagnostic,
    pos: usize = 0,
    location: Location = .{},
    location_buf: [4352]u8 = undefined,
    names: [32][]const u8 = undefined,
    count: usize = 0,
    directives: usize = 0,
    html: Context = .{},

    fn fail(p: *Parser, offset: usize, message: []const u8) error{InvalidTemplate} {
        p.diagnostic.* = .{ .offset = offset, .message = message };
        return error.InvalidTemplate;
    }

    fn here(p: *Parser, at: usize) Error![]const u8 {
        p.directives += 1;
        if (p.directives > 4096) return p.fail(at, "template exceeds 4096 directives");
        p.location.advance(p.source, at);
        return std.fmt.bufPrint(&p.location_buf, "{s}:{d}:{d}: {s}", .{
            p.path, p.location.line, p.location.column, p.location.excerpt,
        }) catch unreachable;
    }

    fn skipSpace(p: *Parser) void {
        while (p.pos < p.source.len and std.ascii.isWhitespace(p.source[p.pos])) p.pos += 1;
    }

    fn take(p: *Parser, token: []const u8) bool {
        if (!std.mem.startsWith(u8, p.source[p.pos..], token)) return false;
        p.pos += token.len;
        return true;
    }

    fn directive(p: *Parser, token: []const u8) bool {
        const end = p.pos + token.len;
        if (end < p.source.len and (std.ascii.isAlphanumeric(p.source[end]) or p.source[end] == '_')) return false;
        return p.take(token);
    }

    fn writeLiteral(p: *Parser, text: []const u8) Error!void {
        if (text.len > 0) try p.out.print("try out.writeAll(\"{f}\");\n", .{std.zig.fmtString(text)});
    }

    fn escaped(text: []const u8) bool {
        return text.len >= 2 and text[0] == '@' and std.mem.findScalar(u8, "@{}", text[1]) != null;
    }

    fn literal(p: *Parser, start: usize, end: usize) Error!void {
        const raw_text = p.source[start..end];
        p.html.consume(raw_text) catch return p.fail(end, "unsupported or incomplete HTML context");
        const text = raw_text[0 .. raw_text.len - p.html.cond_strip];
        // Escapes only quote @ and braces, so they never change HTML token boundaries.
        var cursor: usize = 0;
        var from: usize = 0;
        while (std.mem.findScalarPos(u8, text, cursor, '@')) |i| {
            cursor = i + 1;
            if (!escaped(text[i..])) continue;
            try p.writeLiteral(text[from..i]);
            from = cursor;
            cursor += 1;
        }
        try p.writeLiteral(text[from..]);
    }

    fn requireText(p: *Parser, at: usize) Error!void {
        if (p.html.mode != .text) return p.fail(at, "blocks and partials must start and end in HTML text");
    }

    fn body(p: *Parser, depth: usize, opener: usize) Error!void {
        var start = p.pos;
        while (p.pos < p.source.len) {
            const at = p.pos;
            if (depth != 0 and p.take("}")) {
                try p.literal(start, at);
                return p.requireText(at);
            } else if (p.take("{{")) {
                try p.literal(start, at);
                try p.interpolate(at);
            } else if (p.directive("@include")) {
                try p.literal(start, at);
                try p.requireText(at);
                try p.include(at);
            } else if (escaped(p.source[at..])) {
                p.pos += 2;
                continue;
            } else if (p.source[at] == '@' and (p.directive("@if") or p.directive("@for"))) {
                try p.literal(start, at);
                try p.requireText(at);
                try p.block(at, depth, p.source[at + 1] == 'f');
            } else {
                p.pos += 1;
                continue;
            }
            start = p.pos;
        }
        if (depth != 0) return p.fail(opener, "unclosed block, expected '}'");
        try p.literal(start, p.pos);
        try p.requireText(p.pos);
    }

    // The expression compiler owns token validation, including escape sequences.
    fn expression(p: *Parser, at: usize, close: []const u8) Error![]const u8 {
        const start = p.pos;
        var quote: ?u8 = null;
        var parens: usize = 0;
        while (p.pos < p.source.len) : (p.pos += 1) {
            if (p.pos - start > 4096) return p.fail(at, "expression exceeds 4096 bytes");
            const c = p.source[p.pos];
            if (quote) |q| {
                if (c == '\\' and p.pos + 1 < p.source.len) {
                    p.pos += 1;
                } else if (c == q) quote = null;
            } else if (parens == 0 and p.take(close)) {
                return std.mem.trim(u8, p.source[start .. p.pos - close.len], &std.ascii.whitespace);
            } else switch (c) {
                '\'', '"' => quote = c,
                '(' => parens += 1,
                ')' => parens -|= 1,
                else => {},
            }
        }
        return p.fail(at, "unterminated template expression");
    }

    fn emit(p: *Parser, at: usize, value: []const u8, loc: []const u8) Error!void {
        expr.emit(p.out, value, p.names[0..p.count], loc) catch |err| switch (err) {
            error.InvalidExpression => return p.fail(at, "invalid template expression"),
            error.WriteFailed => return error.WriteFailed,
        };
    }

    fn interpolate(p: *Parser, at: usize) Error!void {
        const value = try p.expression(at, "}}");
        const loc = try p.here(at);
        if (p.html.mode == .cond_attr) {
            if (p.pos >= p.source.len or p.source[p.pos] != p.html.quote)
                return p.fail(at, "conditional boolean attribute must contain only one expression");
            p.pos += 1;
            p.html.mode = .cond_attr_after;
            try p.out.writeAll("if (view.condition(");
            try p.emit(at, value, loc);
            try p.out.print(", \"{f}\" ++ trace)) try out.writeAll(\" {s}\");\n", .{ std.zig.fmtString(loc), p.html.attr });
            return;
        }
        const output = p.html.output(p.source[p.pos..]) orelse
            return p.fail(at, "unsupported dynamic HTML attribute or partial URL");
        try p.out.print("try view.{s}(out, ", .{@tagName(output)});
        try p.emit(at, value, loc);
        try p.out.print(", \"{f}\" ++ trace);\n", .{std.zig.fmtString(loc)});
    }

    // A partial is an explicit build import, never a template-controlled file path.
    fn include(p: *Parser, at: usize) Error!void {
        p.skipSpace();
        if (!p.take("(")) return p.fail(at, "expected '(' after @include");
        const args = try p.expression(at, ")");
        const comma = std.mem.findScalar(u8, args, ',') orelse return p.fail(at, "expected @include(name, value)");
        const name = std.mem.trim(u8, args[0..comma], &std.ascii.whitespace);
        if (!std.zig.isValidId(name)) return p.fail(at, "invalid partial name");
        const loc = try p.here(at);
        try p.out.print("try @import(\"{s}\").renderFrom(out, ", .{name});
        try p.emit(at, args[comma + 1 ..], loc);
        try p.out.print(", \"\\nincluded from {f}\" ++ trace);\n", .{std.zig.fmtString(loc)});
    }

    const Capture = struct { item: []const u8, index: ?[]const u8 = null };

    fn checkCaptureName(p: *Parser, start: usize, name: []const u8) Error!void {
        if (!std.zig.isValidId(name)) return p.fail(start, "invalid capture name");
        for ([_][]const u8{ "_", "true", "false", "null" }) |reserved| {
            if (std.mem.eql(u8, name, reserved)) return p.fail(start, "invalid capture name");
        }
        for (p.names[0..p.count]) |active| {
            if (std.mem.eql(u8, active, name)) return p.fail(start, "capture shadows an active binding");
        }
    }

    fn capture(p: *Parser, loop: bool) Error!?Capture {
        if (!p.take("|")) return null;
        const start = p.pos;
        p.pos = std.mem.findScalarPos(u8, p.source, start, '|') orelse return p.fail(start, "unterminated capture");
        const raw = p.source[start..p.pos];
        p.pos += 1;
        var result: Capture = .{ .item = std.mem.trim(u8, raw, &std.ascii.whitespace) };
        if (std.mem.findScalar(u8, raw, ',')) |comma| {
            if (!loop) return p.fail(start, "invalid capture name");
            result.item = std.mem.trim(u8, raw[0..comma], &std.ascii.whitespace);
            const idx = std.mem.trim(u8, raw[comma + 1 ..], &std.ascii.whitespace);
            if (std.mem.eql(u8, result.item, idx)) return p.fail(start, "capture shadows an active binding");
            try p.checkCaptureName(start, idx);
            result.index = idx;
        }
        try p.checkCaptureName(start, result.item);
        p.skipSpace();
        return result;
    }

    fn block(p: *Parser, at: usize, depth: usize, loop: bool) Error!void {
        if (depth == p.names.len) return p.fail(at, "template nesting exceeds 32 blocks");
        p.skipSpace();
        if (!p.take("(")) return p.fail(at, "expected '(' after block directive");
        const value = try p.expression(at, ")");
        p.skipSpace();
        const binding = try p.capture(loop);
        if (loop and binding == null) return p.fail(at, "expected a loop capture");
        if (!p.take("{")) return p.fail(at, "expected '{' after block header");
        const loc = try p.here(at);
        if (loop) {
            const cap = binding.?;
            const added: usize = if (cap.index != null) 2 else 1;
            if (p.count + added > p.names.len) return p.fail(at, "template nesting exceeds 32 blocks");
            try p.out.print("{{\nvar empty_{d} = true;\nfor (view.iterable(", .{depth});
            try p.emit(at, value, loc);
            if (cap.index) |idx| {
                try p.out.print(", \"{f}\" ++ trace), 0..) |local_{s}, local_{s}| {{\nempty_{d} = false;\n_ = @TypeOf(local_{s});\n_ = @TypeOf(local_{s});\n", .{ std.zig.fmtString(loc), cap.item, idx, depth, cap.item, idx });
                p.names[p.count] = cap.item;
                p.names[p.count + 1] = idx;
            } else {
                try p.out.print(", \"{f}\" ++ trace)) |local_{s}| {{\nempty_{d} = false;\n_ = @TypeOf(local_{s});\n", .{ std.zig.fmtString(loc), cap.item, depth, cap.item });
                p.names[p.count] = cap.item;
            }
            p.count += added;
            try p.body(depth + 1, at);
            p.count -= added;
            try p.out.writeAll("}\n");
            const end = p.pos;
            p.skipSpace();
            if (p.directive("else")) {
                p.skipSpace();
                if (p.take("{")) {
                    try p.out.print("if (empty_{d}) {{\n", .{depth});
                    try p.body(depth + 1, end);
                    try p.out.writeAll("}\n");
                } else p.pos = end;
            } else p.pos = end;
            try p.out.writeAll("}\n");
            return;
        }
        try p.out.writeAll(if (binding != null) "if (view.optional(" else "if (view.condition(");
        try p.emit(at, value, loc);
        try p.out.print(", \"{f}\" ++ trace)) ", .{std.zig.fmtString(loc)});
        if (binding) |cap| {
            if (p.count + 1 > p.names.len) return p.fail(at, "template nesting exceeds 32 blocks");
            try p.out.print("|local_{s}| {{\n_ = @TypeOf(local_{s});\n", .{ cap.item, cap.item });
            p.names[p.count] = cap.item;
            p.count += 1;
        } else try p.out.writeAll("{\n");
        try p.body(depth + 1, at);
        if (binding != null) p.count -= 1;
        const end = p.pos;
        p.skipSpace();
        if (p.directive("else")) {
            p.skipSpace();
            if (p.directive("if")) {
                try p.out.writeAll("} else ");
                return p.block(end, depth + 1, false);
            } else if (p.take("{")) {
                try p.out.writeAll("} else {\n");
                try p.body(depth + 1, end);
            } else p.pos = end;
        } else p.pos = end;
        try p.out.writeAll("}\n");
    }
};

test "reject malformed template at the offending directive" {
    for ([_][]const u8{ "{{ name", "{{ }}", "@for (items) {}", "@if (ok) {", "@if (ok {", "@if (x) |bad-name| {}", "@if (a) |u| {@for (b) |u| {}}" }) |source| {
        var buffer: [4096]u8 = undefined;
        var out = Writer.fixed(&buffer);
        var diag: Diagnostic = .{};
        try std.testing.expectError(error.InvalidTemplate, compile(&out, "page.bz.html", source, &diag));
        try std.testing.expect(diag.message.len > 0);
    }
}

test "emit nested typed blocks, locations, quoted delimiters and literal braces" {
    const source = "p { color: red }\n@if (user) |u| {@for (u.items) |item| {{{ item }}}}{{ \"}}\" }}";
    var buffer: [4096]u8 = undefined;
    var out = Writer.fixed(&buffer);
    var diag: Diagnostic = .{};
    try compile(&out, "page.bz.html", source, &diag);
    for ([_][]const u8{ "p { color: red }", "page.bz.html:2:1", "view.optional(", "view.iterable(", "local_u", "local_item", "\"}}\"" }) |fragment| {
        try std.testing.expect(std.mem.find(u8, out.buffered(), fragment) != null);
    }
}

test "boolean else preserves following text and allows literal delimiters" {
    var buffer: [2048]u8 = undefined;
    var out = Writer.fixed(&buffer);
    var diag: Diagnostic = .{};
    try compile(&out, "p", "@if (show) {yes} else {@{no@}} @@if", &diag);
    for ([_][]const u8{ "view.condition(", "} else {", "\"{no\"", "\"}\"", "\"@if\"" }) |fragment| {
        try std.testing.expect(std.mem.find(u8, out.buffered(), fragment) != null);
    }
}

test "diagnose unclosed directive at its original location" {
    const source = "{{ title }}\r\n  @if (user) |u| {";
    var buffer: [1024]u8 = undefined;
    var out = Writer.fixed(&buffer);
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.InvalidTemplate, compile(&out, "p", source, &diag));
    const loc = locate(source, diag.offset);
    try std.testing.expectEqual(2, loc.line);
    try std.testing.expectEqual(3, loc.column);
    try std.testing.expectEqualStrings("  @if (user) |u| {", loc.excerpt);
}

test "limit nesting, reject unreachable bindings and propagate write failure" {
    var buffer: [16384]u8 = undefined;
    var out = Writer.fixed(&buffer);
    var diag: Diagnostic = .{};
    const nested: [33][10]u8 = @splat("@if (ok) {".*);
    try std.testing.expectError(error.InvalidTemplate, compile(&out, "p", std.mem.asBytes(&nested), &diag));
    try std.testing.expectEqual(32 * "@if (ok) {".len, diag.offset);
    out = .fixed(buffer[0..1]);
    try std.testing.expectError(error.WriteFailed, compile(&out, "p", "text", &diag));
    out = .fixed(&buffer);
    try std.testing.expectError(error.InvalidTemplate, compile(&out, "p", "@if (user) |true| {}", &diag));
}

test "choose output by HTML context across directives and escapes" {
    const source =
        \\<!doctype html><!----><!-- page --><title>{{ name }}</title>
        \\<a HREF = '{{ url }}' class="@@{{ a }}-{{ b }}">{{ label }}</a>
        \\<script>let x="@@"</script><textarea>{{ text }}</textarea>
        \\<img src="{{ img }}" alt='{{ alt }}'>
        \\<script defer src="{{ js }}"></script>
        \\<LINK rel=stylesheet href='{{ css }}' />
    ;
    var buffer: [8192]u8 = undefined;
    var out = Writer.fixed(&buffer);
    var diag: Diagnostic = .{};
    try compile(&out, "p", source, &diag);
    try std.testing.expectEqual(2, std.mem.count(u8, out.buffered(), "try view.url("));
    try std.testing.expectEqual(2, std.mem.count(u8, out.buffered(), "try view.assetUrl("));
    try std.testing.expectEqual(5, std.mem.count(u8, out.buffered(), "try view.attribute("));
    try std.testing.expectEqual(1, std.mem.count(u8, out.buffered(), "try view.write("));
}

test "numeric style attributes emit styleNumber for units, custom properties and functions" {
    const source =
        \\<div style="left: {{ x }}%; top: {{ y }}px; opacity: {{ o }}"></div>
        \\<span style="--pct: {{ p }}%; transform: translate({{ tx }}%, {{ ty }}%)"></span>
        \\<ul style="scroll-behavior: smooth; height: {{ h }}px; overscroll-behavior: contain"></ul>
    ;
    var buffer: [4096]u8 = undefined;
    var out = Writer.fixed(&buffer);
    var diag: Diagnostic = .{};
    try compile(&out, "p", source, &diag);
    try std.testing.expectEqual(7, std.mem.count(u8, out.buffered(), "try view.styleNumber("));
}

test "reject dynamic HTML structure, unsafe values, URL fragments and mismatched block contexts" {
    for ([_][]const u8{
        "<{{ tag }}>",                                   "<a {{ name }}='v'>",                                               "<a title={{ value }}>",                  "<!-- {{ note }} -->",
        "<script>{{ code }}</script>",                   "<STYLE>a { color: {{ color }} }</STYLE>",                          "<b oNClick='{{ code }}'>",               "<b style='{{ css }}'>",
        "<iframe srcdoc='{{ x }}'>",                     "<img srcset='/{{ x }}'>",                                          "<a href='//{{ path }}'>",                "<img src='{{ base }}.png'>",
        "<a href='{{ a }}{{ b }}'>",                     "<a title='@include(name, item)'>",                                 "<a @if (flag) {title='hi'}>",            "@if (x) {<a title='} {{ x }}'>",
        "@if (x) {} else {<script>}{{ code }}",          "@for (rows) |row| {<a href='}",                                    "<a title='",                             "<svg>{{ x }}</svg>",
        "<script src='/{{ x }}'></script>",              "<math>{{ x }}</math>",                                             "<xmp>{{ x }}</xmp>",                     "<title></ti{{ x }}></title>",
        "<iframe src='{{ x }}'></iframe>",               "<script/>{{ x }}</script>",                                        "<b title='{{ x }}'onclick='{{ x }}'>",   "<!---->{{ x }}<",
        "<meta http-equiv='refresh' content='{{ x }}'>", "<meta content='{{ x }}' http-equiv='refresh'>",                    "<button onclick?='{{ x }}'>",            "<option selected?='yes{{ x }}'>",
        "<option selected?='{{ x }}yes'>",               "<div style='{{ prop }}: 10px'>",                                   "<div style='background: url({{ x }})'>", "<div style='left: {{ x }}bad'>",
        "<div style='left: {{ x }}%; {{ y }}'>",         "<div style='left: {{ x }}px; background: url(https://a.test/x)'>",
    }) |source| {
        var buffer: [2048]u8 = undefined;
        var out = Writer.fixed(&buffer);
        var diag: Diagnostic = .{};
        try std.testing.expectError(error.InvalidTemplate, compile(&out, "p", source, &diag));
        try std.testing.expect(diag.message.len > 0);
    }
}
