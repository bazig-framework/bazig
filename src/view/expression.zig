const std = @import("std");
const Writer = std.Io.Writer;
const Token = std.zig.Token;
const Error = error{ InvalidExpression, WriteFailed };

/// All slices are borrowed for this call.
pub fn emit(out: *Writer, expression: []const u8, captures: []const []const u8, loc: []const u8) Error!void {
    var buf: [4096:0]u8 = undefined;
    if (expression.len > buf.len) return error.InvalidExpression;
    @memcpy(buf[0..expression.len], expression);
    buf[expression.len] = 0;
    var lexer = std.zig.Tokenizer.init(buf[0..expression.len :0]);
    var tokens: [256]Token = undefined;
    var count: usize = 0;
    var end: usize = 0;
    while (true) {
        const tok = lexer.next();
        if (std.mem.trim(u8, expression[end..tok.loc.start], " \t\r\n").len != 0) return error.InvalidExpression;
        if (tok.tag == .eof) break;
        if (count == tokens.len or tok.tag == .invalid) return error.InvalidExpression;
        if (tok.tag == .identifier and expression[tok.loc.start] == '@') return error.InvalidExpression;
        tokens[count] = tok;
        count += 1;
        end = tok.loc.end;
    }

    var p: Parser = .{ .tokens = tokens[0..count], .source = expression, .captures = captures, .loc = loc, .out = out };
    var filters: usize = 0;
    while (p.tokens.len >= 2 and p.tokens[p.tokens.len - 2].tag == .pipe) {
        const name = p.tokens[p.tokens.len - 1];
        if (name.tag != .identifier or filters == 32) return error.InvalidExpression;
        try out.print("model.{s}(", .{p.text(name)});
        p.tokens.len -= 2;
        filters += 1;
    }
    try p.expr(0);
    if (p.tokens.len != 0) return error.InvalidExpression;
    try out.splatByteAll(')', filters);
}

const Parser = struct {
    tokens: []const Token,
    source: []const u8,
    captures: []const []const u8,
    loc: []const u8,
    out: *Writer,

    fn text(p: Parser, tok: Token) []const u8 {
        return p.source[tok.loc.start..tok.loc.end];
    }

    fn peek(p: Parser) Token.Tag {
        return if (p.tokens.len == 0) .eof else p.tokens[0].tag;
    }

    fn take(p: *Parser, tag: Token.Tag) bool {
        if (p.peek() != tag) return false;
        p.tokens = p.tokens[1..];
        return true;
    }

    fn expr(p: *Parser, depth: usize) Error!void {
        if (depth >= 32) return error.InvalidExpression;
        while (true) {
            if (p.take(.bang)) try p.out.writeByte('!');
            if (p.take(.minus)) try p.out.writeByte('-');
            switch (p.peek()) {
                .identifier => try p.path(depth),
                .string_literal, .number_literal, .char_literal => {
                    try p.out.writeAll(p.text(p.tokens[0]));
                    p.tokens = p.tokens[1..];
                },
                .l_paren => {
                    p.tokens = p.tokens[1..];
                    try p.out.writeByte('(');
                    try p.expr(depth + 1);
                    if (!p.take(.r_paren)) return error.InvalidExpression;
                    try p.out.writeByte(')');
                },
                else => return error.InvalidExpression,
            }
            switch (p.peek()) {
                .keyword_and, .keyword_or, .equal_equal, .bang_equal, .angle_bracket_left, .angle_bracket_left_equal, .angle_bracket_right, .angle_bracket_right_equal => {
                    try p.out.print(" {s} ", .{p.text(p.tokens[0])});
                    p.tokens = p.tokens[1..];
                },
                else => return,
            }
        }
    }

    fn path(p: *Parser, depth: usize) Error!void {
        const start = p.tokens;
        const root = p.text(start[0]);
        p.tokens = p.tokens[1..];
        for ([_][]const u8{ "true", "false", "null" }) |literal| {
            if (std.mem.eql(u8, root, literal)) return p.out.writeAll(root);
        }
        while (p.take(.period)) {
            if (!p.take(.identifier)) return error.InvalidExpression;
        }
        const path_tokens = start[0 .. start.len - p.tokens.len];
        const call = p.take(.l_paren);
        const captured = for (p.captures) |name| {
            if (std.mem.eql(u8, name, root)) break true;
        } else false;
        if (captured and call and path_tokens.len == 1) return error.InvalidExpression;
        const fields = if (call) path_tokens.len / 2 else path_tokens.len / 2 + 1;
        if (fields > 32) return error.InvalidExpression;
        const first: usize = @intFromBool(captured);
        for (first..fields) |_| try p.out.writeAll("view.field(");
        if (captured) try p.out.print("local_{s}", .{root}) else try p.out.writeAll("model");
        for (first..fields) |i| {
            try p.out.print(", \"{s}\", \"{f}\" ++ trace)", .{ p.text(path_tokens[2 * i]), std.zig.fmtString(p.loc) });
        }
        if (!call) return;
        try p.out.print(".{s}(", .{p.text(path_tokens[path_tokens.len - 1])});
        if (p.peek() != .r_paren) {
            while (true) {
                try p.expr(depth + 1);
                if (!p.take(.comma)) break;
                try p.out.writeAll(", ");
            }
        }
        if (!p.take(.r_paren)) return error.InvalidExpression;
        try p.out.writeByte(')');
    }
};

test "bindings, helper calls, methods and filters" {
    var buf: [1024]u8 = undefined;
    var out = Writer.fixed(&buf);
    try emit(&out, "greet(user.name, item.label(\"}}\")) | upper", &.{"item"}, "p:1:2: \"x\"");
    try std.testing.expectEqualStrings(
        \\model.upper(model.greet(view.field(view.field(model, "user", "p:1:2: \"x\"" ++ trace), "name", "p:1:2: \"x\"" ++ trace), local_item.label("}}")))
    , out.buffered());
    out = .fixed(&buf);
    try emit(&out, "!(n <= -2 or n == null) and true", &.{"n"}, "p");
    try std.testing.expectEqualStrings("!(local_n <= -2 or local_n == null) and true", out.buffered());
    out = .fixed(&buf);
    try emit(&out, "row.id | label | upper", &.{"row"}, "p");
    try std.testing.expectEqualStrings(
        \\model.upper(model.label(view.field(local_row, "id", "p" ++ trace)))
    , out.buffered());
    out = .fixed(buf[0..3]);
    try std.testing.expectError(error.WriteFailed, emit(&out, "title", &.{}, "p"));
}

test "invalid syntax and excessive expressions fail before Zig compilation" {
    var buf: [1024]u8 = undefined;
    for ([_][]const u8{
        "",        "a.b.", "a=b",   "x; y", "const x = 1", "@import(\"std\")",          "foo({})",
        "foo(,x)", "x | ", "x and", "a b",  "x // hello",  &@as([4097]u8, @splat('a')), "((((((((((((((((((((((((((((((((((a))))))))))))))))))))))))))))))))))",
    }) |source| {
        var out = Writer.fixed(&buf);
        try std.testing.expectError(error.InvalidExpression, emit(&out, source, &.{}, "p"));
    }
}
