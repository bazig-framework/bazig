const std = @import("std");
const bazig = @import("bazig");
const paths = @import("paths.zig");
const valid = paths.valid;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Borrowed only while Manifest.init runs.
pub const Input = struct { name: Bytes, bytes: Bytes, fingerprint: bool = true };

/// Owns all entries and strings in one caller-backed arena. Their slices remain valid until deinit.
pub const Manifest = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,

    pub const Entry = struct {
        name: Bytes,
        path: Bytes,
        etag: ?Bytes = null,
        gzip: ?Bytes = null,
        gzip_etag: ?Bytes = null,
        br: ?Bytes = null,
        br_etag: ?Bytes = null,
    };
    pub const max_entries = 4096;
    pub const max_bytes = 16 * 1024 * 1024;
    const min_compress_bytes = 256;

    pub fn init(gpa: Allocator, inputs: []const Input) !Manifest {
        if (inputs.len > max_entries) return error.ManifestTooLarge;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(Entry, inputs.len);
        for (entries, inputs) |*entry, input| {
            if (!valid(input.name)) return error.InvalidPath;
            const name = try a.dupe(u8, input.name);
            var digest: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(input.bytes, &digest, .{});
            const hex = std.fmt.bytesToHex(digest, .lower);
            const ext = std.fs.path.extension(name);
            const dest = if (input.fingerprint)
                try std.fmt.allocPrint(a, "{s}.{s}{s}", .{ name[0 .. name.len - ext.len], hex[0..32], ext })
            else
                name;
            if (!valid(dest)) return error.InvalidPath;
            const etag = try std.fmt.allocPrint(a, "\"{s}\"", .{hex});
            var gzip_bytes: ?Bytes = null;
            var gzip_etag: ?Bytes = null;
            var br_bytes: ?Bytes = null;
            var br_etag: ?Bytes = null;
            if (input.bytes.len >= min_compress_bytes) {
                if (paths.mime(name)) |ct| if (paths.compressible(ct)) {
                    if (bazig.compress.encode(gpa, .gzip, input.bytes)) |res| {
                        defer res.deinit(gpa);
                        if (res.encoding == .gzip and res.bytes.len < input.bytes.len) {
                            gzip_bytes = try a.dupe(u8, res.bytes);
                            gzip_etag = try std.fmt.allocPrint(a, "\"{s}-gzip\"", .{hex});
                        }
                    } else |_| {}
                    if (bazig.compress.brotli_enabled) {
                        if (bazig.compress.encode(gpa, .br, input.bytes)) |res| {
                            defer res.deinit(gpa);
                            if (res.encoding == .br and res.bytes.len < input.bytes.len) {
                                br_bytes = try a.dupe(u8, res.bytes);
                                br_etag = try std.fmt.allocPrint(a, "\"{s}-br\"", .{hex});
                            }
                        } else |_| {}
                    }
                };
            }
            entry.* = .{
                .name = name,
                .path = dest,
                .etag = etag,
                .gzip = gzip_bytes,
                .gzip_etag = gzip_etag,
                .br = br_bytes,
                .br_etag = br_etag,
            };
        }
        try sortUnique(entries);
        return .{ .arena = arena, .entries = entries };
    }

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn path(self: *const Manifest, name: Bytes) !Bytes {
        const index = std.sort.binarySearch(Entry, self.entries, name, struct {
            fn compare(key: Bytes, entry: Entry) std.math.Order {
                return std.mem.order(u8, key, entry.name);
            }
        }.compare) orelse return error.MissingAsset;
        return self.entries[index].path;
    }

    pub fn write(self: *const Manifest, out: *std.Io.Writer) !void {
        try out.writeByte('{');
        for (self.entries, 0..) |entry, i| {
            if (i != 0) try out.writeByte(',');
            try std.json.Stringify.encodeJsonString(entry.name, .{}, out);
            try out.writeByte(':');
            try std.json.Stringify.encodeJsonString(entry.path, .{}, out);
        }
        try out.writeByte('}');
    }

    pub fn parse(gpa: Allocator, bytes: Bytes) !Manifest {
        if (bytes.len > max_bytes) return error.ManifestTooLarge;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var scanner = std.json.Scanner.initCompleteInput(gpa, bytes);
        defer scanner.deinit();
        const entries = read(arena.allocator(), &scanner) catch |err| switch (err) {
            error.OutOfMemory, error.ManifestTooLarge => return err,
            else => return error.InvalidManifest,
        };
        try sortUnique(entries);
        return .{ .arena = arena, .entries = entries };
    }

    fn read(a: Allocator, scanner: *std.json.Scanner) ![]Entry {
        if (try scanner.next() != .object_begin) return error.InvalidManifest;
        var entries: std.ArrayList(Entry) = .empty;
        while (try scanner.peekNextTokenType() != .object_end) {
            if (entries.items.len == max_entries) return error.ManifestTooLarge;
            const name = try readPath(a, scanner);
            const dest = try readPath(a, scanner);
            if (!std.mem.eql(u8, name, dest)) {
                const hash = hashPart(name, dest) orelse return error.InvalidManifest;
                for (hash) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidManifest;
            }
            try entries.append(a, .{ .name = name, .path = dest });
        }
        _ = try scanner.next();
        if (try scanner.next() != .end_of_document) return error.InvalidManifest;
        return entries.items;
    }

    fn readPath(a: Allocator, scanner: *std.json.Scanner) !Bytes {
        if (try scanner.peekNextTokenType() != .string) return error.InvalidManifest;
        const value = (try scanner.nextAllocMax(a, .alloc_always, 1024)).allocated_string;
        if (!valid(value)) return error.InvalidManifest;
        return value;
    }

    fn sortUnique(entries: []Entry) !void {
        inline for (.{ "path", "name" }) |key| {
            std.mem.sort(Entry, entries, {}, struct {
                fn less(_: void, lhs: Entry, rhs: Entry) bool {
                    return std.mem.lessThan(u8, @field(lhs, key), @field(rhs, key));
                }
            }.less);
            for (entries, 0..) |entry, i| {
                if (i == 0 or !std.mem.eql(u8, @field(entry, key), @field(entries[i - 1], key))) continue;
                if (std.mem.eql(u8, entry.name, entries[i - 1].name)) return error.DuplicateName;
                return error.DuplicatePath;
            }
        }
    }

    fn fingerprint(bytes: Bytes) [32]u8 {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &digest, .{});
        return std.fmt.bytesToHex(digest[0..16].*, .lower);
    }

    fn hashPart(name: Bytes, dest: Bytes) ?Bytes {
        if (dest.len != name.len + 33) return null;
        const ext = std.fs.path.extension(name);
        const at = name.len - ext.len;
        if (dest[at] != '.' or !std.mem.startsWith(u8, dest, name[0..at]) or !std.mem.endsWith(u8, dest, ext)) return null;
        return dest[at + 1 ..][0..32];
    }

    pub fn matches(name: Bytes, dest: Bytes, bytes: Bytes) bool {
        if (!valid(name) or !valid(dest)) return false;
        if (std.mem.eql(u8, name, dest)) return true;
        return std.mem.eql(u8, hashPart(name, dest) orelse return false, &fingerprint(bytes));
    }
};

pub const matches = Manifest.matches;
