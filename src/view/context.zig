//! Names borrow the immutable template.
const std = @import("std");
const Context = @This();
const eq = std.ascii.eqlIgnoreCase;
const spaces = " \t\n\r\x0c";
const Error = error{UnsupportedHtml};
pub const Output = enum { write, attribute, url, assetUrl, urlSegment, rootSegment, srcset, styleNumber };

mode: enum { text, quoted, rcdata, cond_attr, cond_attr_after } = .text,
tag: []const u8 = "",
attr: []const u8 = "",
quote: u8 = 0,
empty: bool = false,
url_prefix: bool = false,
url_root: bool = false,
style_ok: bool = false,
tag_has_http_equiv: bool = false,
tag_saw_meta_content: bool = false,
tag_link_nav: bool = false,
cond_strip: usize = 0,

const boolean_attrs = [_][]const u8{
    "selected", "checked",     "disabled",  "hidden",     "open",     "required",
    "readonly", "multiple",    "autofocus", "novalidate", "controls", "loop",
    "muted",    "playsinline", "defer",     "async",
};

fn isNavUrlAttr(tag: []const u8, name: []const u8) bool {
    return (eq(name, "href") and oneOf(tag, &.{ "a", "area" })) or
        (eq(name, "src") and oneOf(tag, &.{ "img", "source", "audio", "video", "track", "input" })) or
        (eq(name, "action") and eq(tag, "form")) or
        (eq(name, "formaction") and oneOf(tag, &.{ "button", "input" })) or
        (eq(name, "poster") and eq(tag, "video")) or
        (eq(name, "cite") and oneOf(tag, &.{ "blockquote", "q", "ins", "del" }));
}

fn safeUrlPrefix(prefix: []const u8) bool {
    if (prefix.len == 0 or prefix[0] != '/' or std.mem.startsWith(u8, prefix, "//")) return false;
    for (prefix) |c| if (c <= ' ' or c == 0x7f or c == '\\') return false;
    return true;
}

const css_units = [_][]const u8{
    "%",   "px",  "em",  "rem", "vw",  "vh",  "vmin", "vmax", "dvw",  "dvh",
    "svw", "svh", "lvw", "lvh", "cqw", "cqh", "ch",   "ex",   "cap",  "ic",
    "cm",  "mm",  "in",  "pt",  "pc",  "deg", "rad",  "grad", "turn", "fr",
    "ms",  "s",
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (eq(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn hasForbiddenCss(s: []const u8) bool {
    for (s, 0..) |c, i| {
        if ((c < ' ' and c != '\t' and c != '\n' and c != '\r') or c == 0x7f or
            c == '\\' or c == '<' or c == '>' or c == '{' or c == '}' or c == '@') return true;
        if (c == '/' and i + 1 < s.len and s[i + 1] == '*') return true;
        if (c == '*' and i + 1 < s.len and s[i + 1] == '/') return true;
    }
    return containsIgnoreCase(s, "url(") or containsIgnoreCase(s, "expression(") or
        containsIgnoreCase(s, "behavior") or containsIgnoreCase(s, "-moz-binding");
}

fn validCssPropName(input: []const u8) bool {
    const name = std.mem.trim(u8, input, spaces);
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

fn safeStylePrefix(chunk: []const u8, continued: bool) bool {
    if (hasForbiddenCss(chunk)) return false;
    var parts = std.mem.splitScalar(u8, chunk, ';');
    var first = true;
    while (parts.next()) |part| {
        const is_last = parts.rest().len == 0 and (chunk.len == 0 or chunk[chunk.len - 1] != ';');
        if (is_last) {
            if (first and continued) {
                return std.mem.findScalar(u8, part, ':') == null;
            }
            const colon = std.mem.findScalar(u8, part, ':') orelse return false;
            return validCssPropName(part[0..colon]);
        }
        if (first and continued) {
            if (std.mem.findScalar(u8, part, ':') != null) return false;
        } else {
            const trimmed = std.mem.trim(u8, part, spaces);
            if (trimmed.len > 0) {
                const colon = std.mem.findScalar(u8, trimmed, ':') orelse return false;
                if (!validCssPropName(trimmed[0..colon])) return false;
            }
        }
        first = false;
    }
    return false;
}

fn safeStyleFollowing(following: []const u8, quote: u8) bool {
    var i: usize = 0;
    while (i < following.len) : (i += 1) {
        const c = following[i];
        if (c == quote or c == ';' or c == ',' or c == ')' or c == '/' or std.mem.findScalar(u8, spaces, c) != null) {
            const unit = following[0..i];
            return unit.len == 0 or oneOf(unit, &css_units);
        }
    }
    return false;
}

pub fn output(ctx: *Context, following: []const u8) ?Output {
    switch (ctx.mode) {
        .text => return .write,
        .rcdata => return .attribute, // Never allow trusted markup to close these elements.
        .cond_attr, .cond_attr_after => return null,
        .quoted => {},
    }
    const name = ctx.attr;
    if (oneOf(name, &.{
        "id",        "class",    "title",       "lang", "dir",      "role",         "tabindex", "alt",      "width",         "height",
        "name",      "value",    "placeholder", "for",  "datetime", "min",          "max",      "step",     "pattern",       "maxlength",
        "minlength", "rows",     "cols",        "size", "sizes",    "autocomplete", "label",    "download", "popovertarget", "form",
        "list",      "hreflang",
    }) or std.ascii.startsWithIgnoreCase(name, "data-") or std.ascii.startsWithIgnoreCase(name, "aria-")) return .attribute;

    if (eq(ctx.tag, "meta") and eq(name, "content")) {
        if (ctx.tag_has_http_equiv) return null;
        ctx.tag_saw_meta_content = true;
        return .attribute;
    }

    if (eq(name, "style")) {
        if (ctx.style_ok and safeStyleFollowing(following, ctx.quote)) return .styleNumber;
        return null;
    }

    const whole = ctx.empty and following.len > 0 and following[0] == ctx.quote;
    if (eq(name, "srcset") and oneOf(ctx.tag, &.{ "img", "source" })) {
        return if (whole) .srcset else null;
    }
    if (eq(ctx.tag, "script") and eq(name, "src")) return if (whole) .assetUrl else null;
    if (eq(ctx.tag, "link") and eq(name, "href")) {
        if (!whole) return null;
        return if (ctx.tag_link_nav) .url else .assetUrl;
    }
    if (isNavUrlAttr(ctx.tag, name)) {
        if (whole) return .url;
        if (ctx.url_prefix) {
            defer ctx.url_root = false;
            // `/{{ a }}/{{ b }}` with an empty `a` would name the host `b`.
            return if (ctx.url_root and !std.mem.startsWith(u8, following, &.{ctx.quote})) .rootSegment else .urlSegment;
        }
    }
    return null;
}

fn oneOf(value: []const u8, set: []const []const u8) bool {
    for (set) |item| if (eq(item, value)) return true;
    return false;
}

fn trim(bytes: []const u8) []const u8 {
    return std.mem.trimStart(u8, bytes, spaces);
}

fn nameLength(bytes: []const u8) usize {
    for (bytes, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', ':', '-', '_' => {},
        else => return i,
    };
    return bytes.len;
}

/// Consume the literal between two template directives. Structural tokens,
/// comments and raw script/style bodies cannot cross a directive boundary.
pub fn consume(ctx: *Context, bytes: []const u8) Error!void {
    ctx.cond_strip = 0;
    var rest = bytes;
    if (ctx.mode == .cond_attr_after) {
        ctx.mode = .text;
        rest = try ctx.attributes(rest);
    } else if (ctx.mode == .quoted) {
        ctx.empty = false;
        const end = std.mem.findScalar(u8, rest, ctx.quote) orelse {
            if (ctx.url_prefix) {
                for (rest) |c| if (c <= ' ' or c == 0x7f or c == '\\') {
                    ctx.url_prefix = false;
                    break;
                };
            }
            if (ctx.style_ok) {
                ctx.style_ok = safeStylePrefix(rest, true);
            }
            return;
        };
        if (ctx.url_prefix) {
            for (rest[0..end]) |c| if (c <= ' ' or c == 0x7f or c == '\\') return error.UnsupportedHtml;
        }
        if (ctx.style_ok and hasForbiddenCss(rest[0..end])) return error.UnsupportedHtml;
        ctx.url_prefix = false;
        ctx.style_ok = false;
        ctx.mode = .text;
        rest = try ctx.attributes(rest[end + 1 ..]);
    } else if (ctx.mode == .rcdata) rest = try ctx.raw(rest, true);
    while (std.mem.findScalar(u8, rest, '<')) |i| {
        rest = rest[i + 1 ..];
        if (rest.len == 0) return error.UnsupportedHtml;
        if (std.mem.startsWith(u8, rest, "!--")) {
            const end = std.mem.findPos(u8, rest, 3, "--") orelse return error.UnsupportedHtml;
            if (rest[3] == '>' or std.mem.startsWith(u8, rest[3..], "->") or
                end + 2 >= rest.len or rest[end + 2] != '>') return error.UnsupportedHtml;
            rest = rest[end + 3 ..];
        } else if (std.ascii.startsWithIgnoreCase(rest, "!doctype html>")) {
            rest = rest["!doctype html>".len..];
        } else if (rest[0] == '/') {
            const len = nameLength(rest[1..]);
            rest = trim(rest[1 + len ..]);
            if (len == 0 or rest.len == 0 or rest[0] != '>') return error.UnsupportedHtml;
            rest = rest[1..];
        } else if (std.ascii.isAlphabetic(rest[0])) {
            ctx.tag = rest[0..nameLength(rest)];
            ctx.tag_has_http_equiv = false;
            ctx.tag_saw_meta_content = false;
            ctx.tag_link_nav = false;
            if (oneOf(ctx.tag, &.{ "svg", "math", "plaintext", "noscript" })) return error.UnsupportedHtml;
            rest = try ctx.attributes(rest[ctx.tag.len..]);
        } else if (rest[0] == '!' or rest[0] == '?') return error.UnsupportedHtml;
    }
}

fn attributes(ctx: *Context, bytes: []const u8) Error![]const u8 {
    var rest = bytes;
    while (true) {
        const before_ws = rest;
        const spaced = trim(rest);
        if (spaced.len == 0) return error.UnsupportedHtml;
        if (spaced[0] == '>' or std.mem.startsWith(u8, spaced, "/>")) {
            rest = spaced[if (spaced[0] == '>') @as(usize, 1) else 2..];
            if (oneOf(ctx.tag, &.{ "title", "textarea" })) return ctx.raw(rest, true);
            if (oneOf(ctx.tag, &.{ "script", "style", "xmp", "iframe", "noembed", "noframes" })) return ctx.raw(rest, false);
            return rest;
        }
        const len = nameLength(spaced);
        if (len == 0 or spaced.len == rest.len) return error.UnsupportedHtml;
        ctx.attr = spaced[0..len];
        rest = spaced[len..];
        if (eq(ctx.tag, "meta") and eq(ctx.attr, "http-equiv")) {
            if (ctx.tag_saw_meta_content) return error.UnsupportedHtml;
            ctx.tag_has_http_equiv = true;
        }
        if (rest.len > 0 and rest[0] == '?') {
            if (!oneOf(ctx.attr, &boolean_attrs)) return error.UnsupportedHtml;
            const after_q = trim(rest[1..]);
            if (after_q.len == 0 or after_q[0] != '=') return error.UnsupportedHtml;
            const after_eq = trim(after_q[1..]);
            if (after_eq.len != 1 or (after_eq[0] != '"' and after_eq[0] != '\'')) return error.UnsupportedHtml;
            ctx.quote = after_eq[0];
            ctx.mode = .cond_attr;
            ctx.cond_strip = before_ws.len;
            return "";
        }
        const after_name = trim(rest);
        if (after_name.len == 0 or after_name[0] != '=') continue;
        rest = trim(after_name[1..]);
        if (rest.len == 0) return error.UnsupportedHtml;
        if (rest[0] == '"' or rest[0] == '\'') {
            ctx.quote = rest[0];
            rest = rest[1..];
            const end = std.mem.findScalar(u8, rest, ctx.quote) orelse {
                ctx.mode = .quoted;
                ctx.empty = rest.len == 0;
                ctx.url_prefix = isNavUrlAttr(ctx.tag, ctx.attr) and safeUrlPrefix(rest);
                ctx.url_root = rest.len == 1;
                ctx.style_ok = eq(ctx.attr, "style") and safeStylePrefix(rest, false);
                return "";
            };
            const val = rest[0..end];
            if (eq(ctx.tag, "link") and eq(ctx.attr, "rel") and (eq(val, "canonical") or eq(val, "alternate"))) {
                ctx.tag_link_nav = true;
            }
            rest = rest[end + 1 ..];
        } else {
            const end = std.mem.findAny(u8, rest, spaces ++ ">'\"=<\x60") orelse return error.UnsupportedHtml;
            if (end == 0) return error.UnsupportedHtml;
            const val = rest[0..end];
            if (eq(ctx.tag, "link") and eq(ctx.attr, "rel") and (eq(val, "canonical") or eq(val, "alternate"))) {
                ctx.tag_link_nav = true;
            }
            rest = rest[end..];
        }
    }
}

fn raw(ctx: *Context, bytes: []const u8, rcdata: bool) Error![]const u8 {
    var rest = bytes;
    while (std.mem.findScalar(u8, rest, '<')) |i| {
        rest = rest[i + 1 ..];
        // Reject legacy script escaping and partial closing tags.
        if (std.mem.startsWith(u8, rest, "!--")) return error.UnsupportedHtml;
        if (rest.len != 0 and rest[0] == '/' and std.ascii.startsWithIgnoreCase(rest[1..], ctx.tag)) {
            const after = trim(rest[1 + ctx.tag.len ..]);
            if (after.len == 0 or after[0] != '>') return error.UnsupportedHtml;
            ctx.mode = .text;
            return after[1..];
        }
        if (rcdata) return error.UnsupportedHtml;
    }
    if (!rcdata) return error.UnsupportedHtml;
    ctx.mode = .rcdata;
    return "";
}
