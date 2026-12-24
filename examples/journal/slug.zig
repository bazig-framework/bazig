const std = @import("std");

pub const max_len = 80;

const Folding = struct { u21, []const u8 };

const folding = [_]Folding{
    .{ 'à', "a" },
    .{ 'á', "a" },
    .{ 'â', "a" },
    .{ 'ã', "a" },
    .{ 'ä', "a" },
    .{ 'å', "a" },
    .{ 'æ', "ae" },
    .{ 'ç', "c" },
    .{ 'è', "e" },
    .{ 'é', "e" },
    .{ 'ê', "e" },
    .{ 'ë', "e" },
    .{ 'ì', "i" },
    .{ 'í', "i" },
    .{ 'î', "i" },
    .{ 'ï', "i" },
    .{ 'ñ', "n" },
    .{ 'ò', "o" },
    .{ 'ó', "o" },
    .{ 'ô', "o" },
    .{ 'õ', "o" },
    .{ 'ö', "o" },
    .{ 'ø', "o" },
    .{ 'œ', "oe" },
    .{ 'ù', "u" },
    .{ 'ú', "u" },
    .{ 'û', "u" },
    .{ 'ü', "u" },
    .{ 'ý', "y" },
    .{ 'ÿ', "y" },
    .{ 'ß', "ss" },
    .{ 'À', "a" },
    .{ 'Á', "a" },
    .{ 'Â', "a" },
    .{ 'Ã', "a" },
    .{ 'Ä', "a" },
    .{ 'Å', "a" },
    .{ 'Æ', "ae" },
    .{ 'Ç', "c" },
    .{ 'È', "e" },
    .{ 'É', "e" },
    .{ 'Ê', "e" },
    .{ 'Ë', "e" },
    .{ 'Ì', "i" },
    .{ 'Í', "i" },
    .{ 'Î', "i" },
    .{ 'Ï', "i" },
    .{ 'Ñ', "n" },
    .{ 'Ò', "o" },
    .{ 'Ó', "o" },
    .{ 'Ô', "o" },
    .{ 'Õ', "o" },
    .{ 'Ö', "o" },
    .{ 'Ø', "o" },
    .{ 'Œ', "oe" },
    .{ 'Ù', "u" },
    .{ 'Ú', "u" },
    .{ 'Û', "u" },
    .{ 'Ü', "u" },
    .{ 'Ý', "y" },
    .{ 'Ÿ', "y" },
};

/// A slug for `title` written into `buffer`, which needs `max_len` bytes.
pub fn fromTitle(buffer: []u8, title: []const u8) []const u8 {
    var n: usize = 0;
    var gap = false;
    var it = (std.unicode.Utf8View.init(title) catch return fallback(buffer)).iterator();
    while (it.nextCodepoint()) |cp| {
        var ascii: [1]u8 = undefined;
        const piece: []const u8 = if (cp < 128 and std.ascii.isAlphanumeric(@intCast(cp))) blk: {
            ascii[0] = std.ascii.toLower(@intCast(cp));
            break :blk &ascii;
        } else for (folding) |entry| {
            if (entry[0] == cp) break entry[1];
        } else {
            gap = true;
            continue;
        };
        if (n + piece.len + 1 > @min(buffer.len, max_len)) break;
        if (gap and n > 0) {
            buffer[n] = '-';
            n += 1;
        }
        gap = false;
        @memcpy(buffer[n..][0..piece.len], piece);
        n += piece.len;
    }
    return if (n == 0) fallback(buffer) else buffer[0..n];
}

fn fallback(buffer: []u8) []const u8 {
    @memcpy(buffer[0..7], "article");
    return buffer[0..7];
}

pub fn valid(text: []const u8) bool {
    if (text.len == 0 or text.len > max_len or text[0] == '-' or text[text.len - 1] == '-') return false;
    for (text, 0..) |c, i| {
        if (c == '-') {
            if (text[i - 1] == '-') return false;
        } else if (!std.ascii.isDigit(c) and !std.ascii.isLower(c)) return false;
    }
    return true;
}
