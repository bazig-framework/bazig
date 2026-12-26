const std = @import("std");
const bazig = @import("bazig");
const paths = @import("paths.zig");
const files = @import("files.zig");
const root = @import("root.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

/// Owns all chunks and strings in one caller-backed arena until `deinit`.
pub const ViteManifest = struct {
    arena: std.heap.ArenaAllocator,
    chunks: []const Chunk,

    pub const Chunk = struct {
        key: Bytes,
        file: Bytes,
        is_entry: bool = false,
        css: []const Bytes = &.{},
        imports: []const Bytes = &.{},
        assets: []const Bytes = &.{},
    };

    pub const max_entries = 4096;
    pub const max_bytes = 16 * 1024 * 1024;

    pub fn deinit(self: *ViteManifest) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Returns a manifest-owned pointer valid until `deinit`.
    pub fn chunk(self: *const ViteManifest, name: Bytes) !*const Chunk {
        const idx = self.indexOf(name) orelse return error.MissingAsset;
        return &self.chunks[idx];
    }

    fn indexOf(self: *const ViteManifest, name: Bytes) ?usize {
        return std.sort.binarySearch(Chunk, self.chunks, name, struct {
            fn compare(key: Bytes, item: Chunk) std.math.Order {
                return std.mem.order(u8, key, item.key);
            }
        }.compare);
    }

    /// Load `.vite/manifest.json` (Vite 5+) or fallback `manifest.json` from `dir`,
    /// never following symlinks. Caller calls `deinit` on the returned manifest.
    pub fn load(gpa: Allocator, io: std.Io, dir: std.Io.Dir, max_bytes_limit: usize) !ViteManifest {
        const bytes = readViteFile(gpa, io, dir, max_bytes_limit) catch |err| switch (err) {
            error.FileNotFound => try files.read(gpa, io, dir, "manifest.json", max_bytes_limit),
            else => return err,
        };
        defer gpa.free(bytes);
        return parse(gpa, bytes);
    }

    fn readViteFile(gpa: Allocator, io: std.Io, dir: std.Io.Dir, limit: usize) ![]u8 {
        var vite_dir = try dir.openDir(io, ".vite", .{ .follow_symlinks = false });
        defer vite_dir.close(io);
        return files.read(gpa, io, vite_dir, "manifest.json", limit);
    }

    pub fn parse(gpa: Allocator, bytes: Bytes) !ViteManifest {
        if (bytes.len > max_bytes) return error.ManifestTooLarge;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var scanner = std.json.Scanner.initCompleteInput(gpa, bytes);
        defer scanner.deinit();
        const chunks = readRoot(arena.allocator(), &scanner) catch |err| switch (err) {
            error.OutOfMemory, error.ManifestTooLarge => return err,
            else => return error.InvalidManifest,
        };
        std.mem.sort(Chunk, chunks, {}, struct {
            fn less(_: void, lhs: Chunk, rhs: Chunk) bool {
                return std.mem.lessThan(u8, lhs.key, rhs.key);
            }
        }.less);
        for (chunks, 0..) |item, i| {
            if (i != 0 and std.mem.eql(u8, item.key, chunks[i - 1].key)) return error.DuplicateName;
        }
        const manifest: ViteManifest = .{ .arena = arena, .chunks = chunks };
        for (chunks) |item| {
            for (item.imports) |imp| {
                if (manifest.indexOf(imp) == null) return error.InvalidManifest;
            }
        }
        return manifest;
    }

    fn readRoot(a: Allocator, scanner: *std.json.Scanner) ![]Chunk {
        if (try scanner.next() != .object_begin) return error.InvalidManifest;
        var list: std.ArrayList(Chunk) = .empty;
        while (try scanner.peekNextTokenType() != .object_end) {
            if (list.items.len == max_entries) return error.ManifestTooLarge;
            const key = try readKey(a, scanner);
            const entry = try readChunk(a, scanner, key);
            try list.append(a, entry);
        }
        _ = try scanner.next();
        if (try scanner.next() != .end_of_document) return error.InvalidManifest;
        return list.items;
    }

    fn readChunk(a: Allocator, scanner: *std.json.Scanner, key: Bytes) !Chunk {
        if (try scanner.next() != .object_begin) return error.InvalidManifest;
        var file: ?Bytes = null;
        var is_entry = false;
        var css: []const Bytes = &.{};
        var imports: []const Bytes = &.{};
        var assets_list: []const Bytes = &.{};
        while (try scanner.peekNextTokenType() != .object_end) {
            const field = try readString(a, scanner);
            if (std.mem.eql(u8, field, "file")) {
                if (file != null) return error.InvalidManifest;
                file = try readPath(a, scanner);
            } else if (std.mem.eql(u8, field, "isEntry")) {
                const tok = try scanner.next();
                if (tok == .true) is_entry = true else if (tok == .false) is_entry = false else return error.InvalidManifest;
            } else if (std.mem.eql(u8, field, "css")) {
                css = try readPathArray(a, scanner, true);
            } else if (std.mem.eql(u8, field, "assets")) {
                assets_list = try readPathArray(a, scanner, true);
            } else if (std.mem.eql(u8, field, "imports")) {
                imports = try readPathArray(a, scanner, false);
            } else {
                try scanner.skipValue();
            }
        }
        _ = try scanner.next();
        return .{
            .key = key,
            .file = file orelse return error.InvalidManifest,
            .is_entry = is_entry,
            .css = css,
            .imports = imports,
            .assets = assets_list,
        };
    }

    fn readString(a: Allocator, scanner: *std.json.Scanner) !Bytes {
        if (try scanner.peekNextTokenType() != .string) return error.InvalidManifest;
        return (try scanner.nextAllocMax(a, .alloc_always, 1024)).allocated_string;
    }

    fn readKey(a: Allocator, scanner: *std.json.Scanner) !Bytes {
        const value = try readString(a, scanner);
        if (value.len == 0) return error.InvalidManifest;
        for (value) |c| if (c <= 32 or c > 126) return error.InvalidManifest;
        return value;
    }

    fn readPath(a: Allocator, scanner: *std.json.Scanner) !Bytes {
        const value = try readString(a, scanner);
        if (!paths.valid(value)) return error.InvalidManifest;
        return value;
    }

    fn readPathArray(a: Allocator, scanner: *std.json.Scanner, public_path: bool) ![]const Bytes {
        if (try scanner.next() != .array_begin) return error.InvalidManifest;
        var list: std.ArrayList(Bytes) = .empty;
        while (try scanner.peekNextTokenType() != .array_end) {
            if (list.items.len == max_entries) return error.ManifestTooLarge;
            const value = if (public_path) try readPath(a, scanner) else try readKey(a, scanner);
            try list.append(a, value);
        }
        _ = try scanner.next();
        return list.items;
    }
};

/// All fields are borrowed. Keep any referenced `ViteManifest` alive until last use.
pub const Vite = struct {
    mode: Mode,
    prefix: Bytes = "/build/",
    origin: Bytes = "",

    pub const Mode = union(enum) {
        manifest: *const ViteManifest,
        dev: Bytes,
    };

    pub fn init(config: bazig.Config, manifest: ?*const ViteManifest, dev_url: ?Bytes) !Vite {
        if (config.development) {
            if (dev_url) |u| if (u.len != 0) {
                try validateDevOrigin(u);
                return .{ .mode = .{ .dev = u } };
            };
        }
        return .{ .mode = .{ .manifest = manifest orelse return error.MissingManifest } };
    }

    /// Return a URL borrowed from `buffer`.
    pub fn url(v: Vite, buffer: []u8, name: Bytes) !Bytes {
        switch (v.mode) {
            .dev => |dev_origin| {
                try validateDevOrigin(dev_origin);
                if (!paths.valid(name)) return error.InvalidPath;
                return std.fmt.bufPrint(buffer, "{s}/{s}", .{ dev_origin, name });
            },
            .manifest => |m| {
                try root.validatePrefixOrigin(v.prefix, v.origin);
                const c = try m.chunk(name);
                return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ v.origin, v.prefix, c.file });
            },
        }
    }

    /// Allocates nothing on the heap.
    pub fn tags(v: Vite, out: *std.Io.Writer, entries: []const Bytes) !void {
        switch (v.mode) {
            .dev => |dev_origin| {
                try validateDevOrigin(dev_origin);
                for (entries) |entry| if (!paths.valid(entry)) return error.InvalidPath;
                var buf: [2600]u8 = undefined;
                const client = try std.fmt.bufPrint(&buf, "{s}/@vite/client", .{dev_origin});
                try out.print("<script type=\"module\" src=\"{f}\"></script>\n", .{bazig.escape(client)});
                for (entries) |entry| {
                    const href = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dev_origin, entry });
                    if (isCss(entry)) {
                        try out.print("<link rel=\"stylesheet\" href=\"{f}\">\n", .{bazig.escape(href)});
                    } else {
                        try out.print("<script type=\"module\" src=\"{f}\"></script>\n", .{bazig.escape(href)});
                    }
                }
            },
            .manifest => |m| {
                try root.validatePrefixOrigin(v.prefix, v.origin);
                for (entries) |entry| if (m.indexOf(entry) == null) return error.MissingAsset;

                var entry_set: [ViteManifest.max_entries]bool = @splat(false);
                var visited: [ViteManifest.max_entries]bool = @splat(false);
                var order: [ViteManifest.max_entries]u16 = undefined;
                var order_len: usize = 0;
                var stack: [ViteManifest.max_entries]u16 = undefined;
                var sp: usize = 0;

                for (entries) |entry| {
                    const idx = m.indexOf(entry).?;
                    entry_set[idx] = true;
                    if (!visited[idx]) {
                        visited[idx] = true;
                        stack[sp] = @intCast(idx);
                        sp += 1;
                        while (sp > 0) {
                            sp -= 1;
                            const cur = stack[sp];
                            order[order_len] = cur;
                            order_len += 1;
                            const imps = m.chunks[cur].imports;
                            var k = imps.len;
                            while (k > 0) {
                                k -= 1;
                                const imp_idx = m.indexOf(imps[k]).?;
                                if (!visited[imp_idx]) {
                                    visited[imp_idx] = true;
                                    stack[sp] = @intCast(imp_idx);
                                    sp += 1;
                                }
                            }
                        }
                    }
                }

                var buf: [2600]u8 = undefined;
                var emitted_css: [256]Bytes = undefined;
                var css_count: usize = 0;
                for (order[0..order_len]) |idx| {
                    const c = &m.chunks[idx];
                    if (isCss(c.file)) try emitUniqueCss(v, out, &buf, &emitted_css, &css_count, c.file);
                    for (c.css) |sheet| try emitUniqueCss(v, out, &buf, &emitted_css, &css_count, sheet);
                }
                for (order[0..order_len]) |idx| {
                    if (entry_set[idx]) continue;
                    const c = &m.chunks[idx];
                    if (isCss(c.file)) continue;
                    const href = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ v.origin, v.prefix, c.file });
                    try out.print("<link rel=\"modulepreload\" href=\"{f}\">\n", .{bazig.escape(href)});
                }
                var emitted_entries: [ViteManifest.max_entries]bool = @splat(false);
                for (entries) |entry| {
                    const idx = m.indexOf(entry).?;
                    if (emitted_entries[idx]) continue;
                    emitted_entries[idx] = true;
                    const c = &m.chunks[idx];
                    if (isCss(c.file)) continue;
                    const href = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ v.origin, v.prefix, c.file });
                    try out.print("<script type=\"module\" src=\"{f}\"></script>\n", .{bazig.escape(href)});
                }
            },
        }
    }

    fn emitUniqueCss(v: Vite, out: *std.Io.Writer, buf: []u8, seen: *[256]Bytes, count: *usize, path: Bytes) !void {
        for (seen[0..count.*]) |prev| if (std.mem.eql(u8, prev, path)) return;
        // shortcut: deduplicates up to 256 CSS links per tags() call; use a larger set if a page ever exceeds 256 stylesheets.
        if (count.* < seen.len) {
            seen[count.*] = path;
            count.* += 1;
        }
        const href = try std.fmt.bufPrint(buf, "{s}{s}{s}", .{ v.origin, v.prefix, path });
        try out.print("<link rel=\"stylesheet\" href=\"{f}\">\n", .{bazig.escape(href)});
    }
};

/// Keep directories, embedded inputs and manifest alive for all requests.
pub const ViteMount = struct {
    manifest: *const ViteManifest,
    prefix: Bytes = "/build/",
    source: root.Mount.Source,
    max_bytes: usize = 8 * 1024 * 1024,
    immutable: Bytes = "public, max-age=31536000, immutable",

    pub fn register(m: ViteMount, app: *bazig.Application, handler: *const fn (*bazig.Context) anyerror!void) !void {
        try root.validatePrefixOrigin(m.prefix, "");
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(app.gpa);
        var buf: [2050]u8 = undefined;
        for (m.manifest.chunks) |c| {
            try registerOne(m, app, handler, &seen, &buf, c.file);
            for (c.css) |p| try registerOne(m, app, handler, &seen, &buf, p);
            for (c.assets) |p| try registerOne(m, app, handler, &seen, &buf, p);
        }
    }

    fn registerOne(
        m: ViteMount,
        app: *bazig.Application,
        handler: *const fn (*bazig.Context) anyerror!void,
        seen: *std.StringHashMapUnmanaged(void),
        buf: []u8,
        path: Bytes,
    ) !void {
        if (seen.contains(path)) return;
        if (paths.mime(path) == null) return error.InvalidAssetType;
        try seen.put(app.gpa, path, {});
        try app.get(try std.fmt.bufPrint(buf, "{s}{s}", .{ m.prefix, path }), handler);
    }

    pub fn serve(m: ViteMount, ctx: *bazig.Context) !void {
        if (!std.mem.startsWith(u8, ctx.route.path, m.prefix)) return error.MissingAsset;
        const path = ctx.route.path[m.prefix.len..];
        if (!m.contains(path)) return error.MissingAsset;
        const bytes = switch (m.source) {
            .embedded => |list| for (list) |item| {
                if (std.mem.eql(u8, item.name, path)) break item.bytes;
            } else return error.MissingAsset,
            .directory => |d| files.read(d.allocator, ctx.io, d.dir, path, m.max_bytes) catch |err| switch (err) {
                error.FileNotFound => {
                    ctx.status = .not_found;
                    return ctx.text("Not found");
                },
                else => return err,
            },
        };
        defer if (m.source == .directory) m.source.directory.allocator.free(bytes);
        if (bytes.len > m.max_bytes) return error.AssetTooLarge;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const gpa = if (m.source == .directory) m.source.directory.allocator else std.heap.page_allocator;
        try @import("root.zig").sendPossiblyCompressed(gpa, ctx, bytes, paths.mime(path) orelse return error.InvalidAssetType, m.immutable, &hex);
    }

    fn contains(m: ViteMount, path: Bytes) bool {
        for (m.manifest.chunks) |c| {
            if (std.mem.eql(u8, c.file, path)) return true;
            for (c.css) |p| if (std.mem.eql(u8, p, path)) return true;
            for (c.assets) |p| if (std.mem.eql(u8, p, path)) return true;
        }
        return false;
    }
};

fn isCss(path: Bytes) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".css");
}

fn validateDevOrigin(origin: Bytes) !void {
    if (origin.len == 0 or origin.len > 512) return error.InvalidOrigin;
    const prefix_len: usize = if (std.mem.startsWith(u8, origin, "http://"))
        "http://".len
    else if (std.mem.startsWith(u8, origin, "https://"))
        "https://".len
    else
        return error.InvalidOrigin;
    const authority = origin[prefix_len..];
    if (authority.len == 0) return error.InvalidOrigin;
    for (authority) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, ".-:[]", c) == null)
            return error.InvalidOrigin;
    }
    const uri = std.Uri.parse(origin) catch return error.InvalidOrigin;
    if (uri.host == null) return error.InvalidOrigin;
}
