const std = @import("std");
const bazig = @import("bazig");

const content_type = "application/atom+xml; charset=utf-8";
const max_timestamp: i64 = 253402300799;

/// Slices are borrowed for the duration of the call.
pub const Feed = struct {
    id: []const u8,
    title: []const u8,
    link: []const u8,
    self_link: ?[]const u8 = null,
    author: []const u8,
    lang: []const u8,
    updated: ?i64 = null,
};

/// Slices are borrowed for the duration of the call.
pub const Entry = struct {
    id: []const u8,
    title: []const u8,
    link: []const u8,
    updated: i64,
    published: ?i64 = null,
    summary: ?[]const u8 = null,
};

/// Errors: `InvalidFeed` for missing fields or an invalid language tag, `InvalidDate` outside
/// 1970–9999 UTC, `InvalidCharacter` for characters outside XML 1.0 or invalid UTF-8.
pub fn write(out: *std.Io.Writer, f: Feed, entries: []const Entry) !void {
    const updated = try validate(f, entries);
    try out.writeAll("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<feed xmlns=\"http://www.w3.org/2005/Atom\" xml:lang=\"");
    try escape(out, f.lang);
    try out.writeAll("\">\n  <id>");
    try escape(out, f.id);
    try out.writeAll("</id>\n  <title>");
    try escape(out, f.title);
    try out.writeAll("</title>\n  <updated>");
    try writeRfc3339(out, updated);
    try out.writeAll("</updated>\n");
    if (f.self_link) |self_link| {
        try out.writeAll("  <link rel=\"self\" href=\"");
        try escape(out, self_link);
        try out.writeAll("\"/>\n");
    }
    try out.writeAll("  <link rel=\"alternate\" href=\"");
    try escape(out, f.link);
    try out.writeAll("\"/>\n  <author><name>");
    try escape(out, f.author);
    try out.writeAll("</name></author>\n");
    for (entries) |entry| {
        try out.writeAll("  <entry>\n    <id>");
        try escape(out, entry.id);
        try out.writeAll("</id>\n    <title>");
        try escape(out, entry.title);
        try out.writeAll("</title>\n    <link rel=\"alternate\" href=\"");
        try escape(out, entry.link);
        try out.writeAll("\"/>\n");
        if (entry.published) |published| {
            try out.writeAll("    <published>");
            try writeRfc3339(out, published);
            try out.writeAll("</published>\n");
        }
        try out.writeAll("    <updated>");
        try writeRfc3339(out, entry.updated);
        try out.writeAll("</updated>\n");
        if (entry.summary) |summary| {
            try out.writeAll("    <summary type=\"text\">");
            try escape(out, summary);
            try out.writeAll("</summary>\n");
        }
        try out.writeAll("  </entry>\n");
    }
    try out.writeAll("</feed>\n");
}

/// All slices are borrowed until return and nothing is allocated.
pub fn send(ctx: *bazig.Context, f: Feed, entries: []const Entry) !void {
    if (ctx.method != .GET and ctx.method != .HEAD) return error.InvalidMethod;
    const updated = try validate(f, entries);
    const tag = etagFor(f, entries, updated);
    var date_buf: [29]u8 = undefined;
    const last_modified = try formatHttpDate(&date_buf, updated);
    const validators = [_]std.http.Header{
        .{ .name = "last-modified", .value = last_modified },
        .{ .name = "cache-control", .value = "no-cache" },
    };
    if (try ctx.response.sendNotModified(&tag, &validators)) return;
    const headers = [_]std.http.Header{
        .{ .name = "etag", .value = &tag },
        .{ .name = "last-modified", .value = last_modified },
        .{ .name = "cache-control", .value = "no-cache" },
    };
    var buf: [1024]u8 = undefined;
    var stream = try ctx.response.beginWithHeaders(ctx.status, content_type, &buf, &headers);
    try write(&stream.writer, f, entries);
    try stream.end();
}

/// Write XML-escaped text or quoted-attribute content. Rejects characters outside
/// XML 1.0 and invalid UTF-8 with `error.InvalidCharacter` before writing anything.
pub fn escape(out: *std.Io.Writer, text: []const u8) !void {
    try validText(text);
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            '&' => try out.writeAll("&amp;"),
            '<' => try out.writeAll("&lt;"),
            '>' => try out.writeAll("&gt;"),
            '"' => try out.writeAll("&quot;"),
            '\'' => try out.writeAll("&apos;"),
            else => {
                const len = try xmlCharLen(text, i);
                try out.writeAll(text[i .. i + len]);
                i += len;
                continue;
            },
        }
        i += 1;
    }
}

fn validate(f: Feed, entries: []const Entry) !i64 {
    if (f.id.len == 0 or f.title.len == 0 or f.link.len == 0 or f.author.len == 0) return error.InvalidFeed;
    if (f.self_link) |link| if (link.len == 0) return error.InvalidFeed;
    if (!validLang(f.lang)) return error.InvalidFeed;
    try validText(f.id);
    try validText(f.title);
    try validText(f.link);
    try validText(f.author);
    if (f.self_link) |link| try validText(link);
    if (f.updated) |updated| try validDate(updated);
    var newest: ?i64 = null;
    for (entries) |entry| {
        if (entry.id.len == 0 or entry.title.len == 0 or entry.link.len == 0) return error.InvalidFeed;
        try validText(entry.id);
        try validText(entry.title);
        try validText(entry.link);
        try validDate(entry.updated);
        if (entry.published) |published| try validDate(published);
        if (entry.summary) |summary| try validText(summary);
        if (newest == null or entry.updated > newest.?) newest = entry.updated;
    }
    if (newest) |updated| return updated;
    return f.updated orelse error.InvalidFeed;
}

fn validLang(tag: []const u8) bool {
    if (tag.len == 0 or tag.len > 35) return false;
    var parts = std.mem.splitScalar(u8, tag, '-');
    var first = true;
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 8) return false;
        for (part) |c| {
            if (first) {
                if (!std.ascii.isAlphabetic(c)) return false;
            } else if (!std.ascii.isAlphanumeric(c)) return false;
        }
        first = false;
    }
    return true;
}

fn validDate(timestamp: i64) !void {
    if (timestamp < 0 or timestamp > max_timestamp) return error.InvalidDate;
}

fn validText(text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) i += try xmlCharLen(text, i);
}

fn xmlCharLen(text: []const u8, i: usize) !usize {
    const c = text[i];
    if (c < 0x80) {
        if (c == '\t' or c == '\n' or c == '\r' or c >= 0x20) return 1;
        return error.InvalidCharacter;
    }
    const len: usize = @intCast(std.unicode.utf8ByteSequenceLength(c) catch return error.InvalidCharacter);
    if (i + len > text.len) return error.InvalidCharacter;
    const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return error.InvalidCharacter;
    if (cp == 0xFFFE or cp == 0xFFFF) return error.InvalidCharacter;
    return len;
}

fn writeRfc3339(out: *std.Io.Writer, timestamp: i64) !void {
    try validDate(timestamp);
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(timestamp) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = es.getDaySeconds();
    try out.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

fn formatHttpDate(buf: *[29]u8, timestamp: i64) ![]const u8 {
    try validDate(timestamp);
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(timestamp) };
    const day = es.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = es.getDaySeconds();
    const weekdays = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekdays[day.day % 7],
        month_day.day_index + 1,
        months[month_day.month.numeric() - 1],
        year_day.year,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

fn etagFor(f: Feed, entries: []const Entry, updated: i64) [66]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hasher, f.id);
    hashBytes(&hasher, f.title);
    hashBytes(&hasher, f.link);
    hashOptional(&hasher, f.self_link);
    hashBytes(&hasher, f.author);
    hashBytes(&hasher, f.lang);
    hashInt(&hasher, updated);
    hashInt(&hasher, @intCast(entries.len));
    for (entries) |entry| {
        hashBytes(&hasher, entry.id);
        hashBytes(&hasher, entry.title);
        hashBytes(&hasher, entry.link);
        hashInt(&hasher, entry.updated);
        if (entry.published) |published| {
            hasher.update("1");
            hashInt(&hasher, published);
        } else hasher.update("0");
        hashOptional(&hasher, entry.summary);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    var tag: [66]u8 = undefined;
    tag[0] = '"';
    @memcpy(tag[1..65], &hex);
    tag[65] = '"';
    return tag;
}

fn hashBytes(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    hasher.update(bytes);
    hasher.update("\x00");
}

fn hashOptional(hasher: *std.crypto.hash.sha2.Sha256, bytes: ?[]const u8) void {
    if (bytes) |value| {
        hasher.update("1");
        hashBytes(hasher, value);
    } else hasher.update("0");
}

fn hashInt(hasher: *std.crypto.hash.sha2.Sha256, value: i64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(i64, &buf, value, .little);
    hasher.update(&buf);
}
