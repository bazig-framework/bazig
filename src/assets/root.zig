const std = @import("std");
const bazig = @import("bazig");
const Bytes = []const u8;
pub const valid = @import("paths.zig").valid;
pub const mime = @import("paths.zig").mime;
pub const Input = @import("manifest.zig").Input;
pub const Manifest = @import("manifest.zig").Manifest;
pub const ViteManifest = @import("vite.zig").ViteManifest;
pub const Vite = @import("vite.zig").Vite;
pub const ViteMount = @import("vite.zig").ViteMount;
pub const DevReload = @import("reload.zig").DevReload;
pub const build = @import("files.zig").build;
pub const read = @import("files.zig").read;

pub fn validatePrefixOrigin(prefix: Bytes, origin: Bytes) !void {
    if (!std.mem.eql(u8, prefix, "/") and (prefix.len < 3 or prefix[0] != '/' or
        prefix[prefix.len - 1] != '/' or !valid(prefix[1 .. prefix.len - 1]))) return error.InvalidPrefix;
    if (origin.len == 0) return;
    if (origin.len > 512 or !std.mem.startsWith(u8, origin, "https://")) return error.InvalidOrigin;
    for (origin[8..]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, ".-:", c) == null)
        return error.InvalidOrigin;
    const uri = std.Uri.parse(origin) catch return error.InvalidOrigin;
    if (uri.host == null) return error.InvalidOrigin;
}

/// All fields are borrowed. Keep the manifest immutable until the last use.
pub const Resolver = struct {
    manifest: *const Manifest,
    prefix: Bytes = "/build/",
    origin: Bytes = "",

    fn validate(r: Resolver) !void {
        return validatePrefixOrigin(r.prefix, r.origin);
    }

    /// Return a URL borrowed from buffer.
    pub fn url(r: Resolver, buffer: []u8, name: Bytes) !Bytes {
        try r.validate();
        return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ r.origin, r.prefix, try r.manifest.path(name) });
    }

    pub fn stylesheet(r: Resolver, out: *std.Io.Writer, name: Bytes) !void {
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(name), ".css")) return error.InvalidAssetType;
        var buf: [2600]u8 = undefined;
        try out.print("<link rel=\"stylesheet\" href=\"{f}\">", .{bazig.escape(try r.url(&buf, name))});
    }

    pub fn script(r: Resolver, out: *std.Io.Writer, name: Bytes) !void {
        const ext = std.fs.path.extension(name);
        if (!std.ascii.eqlIgnoreCase(ext, ".js") and !std.ascii.eqlIgnoreCase(ext, ".mjs")) return error.InvalidAssetType;
        var buf: [2600]u8 = undefined;
        try out.print("<script type=\"module\" src=\"{f}\"></script>", .{bazig.escape(try r.url(&buf, name))});
    }
};

/// Keep directories and configuration alive for all requests. Embedded inputs
/// and their bytes must stay alive and immutable from registration until shutdown.
/// Filesystem reads use the supplied thread-safe allocator for one bounded file and its compressed copy.
pub const Mount = struct {
    pub const Source = union(enum) {
        embedded: []const Input,
        directory: struct { dir: std.Io.Dir, allocator: std.mem.Allocator },
    };

    resolver: Resolver,
    source: Source,
    max_bytes: usize = 8 * 1024 * 1024,
    immutable: Bytes = "public, max-age=31536000, immutable",
    revalidate: Bytes = "no-cache",

    fn embeddedBytes(list: []const Input, name: Bytes) !Bytes {
        for (list) |item| if (std.mem.eql(u8, item.name, name)) return item.bytes;
        return error.MissingAsset;
    }

    fn digestHex(bytes: Bytes) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// Call during startup and discard the app on error.
    pub fn register(m: Mount, app: *bazig.Application, handler: *const fn (*bazig.Context) anyerror!void) !void {
        try m.resolver.validate();
        var buf: [2050]u8 = undefined;
        for (m.resolver.manifest.entries) |entry| {
            if (mime(entry.path) == null) return error.InvalidAssetType;
            if (m.source == .embedded) if (entry.etag) |tag| {
                const bytes = try embeddedBytes(m.source.embedded, entry.name);
                if (!std.mem.eql(u8, tag, "\"" ++ digestHex(bytes) ++ "\"")) return error.AssetMismatch;
            };
            try app.get(try std.fmt.bufPrint(&buf, "{s}{s}", .{ m.resolver.prefix, entry.path }), handler);
        }
    }

    pub fn serve(m: Mount, ctx: *bazig.Context) !void {
        const prefix = m.resolver.prefix;
        if (!std.mem.startsWith(u8, ctx.route.path, prefix)) return error.MissingAsset;
        const path = ctx.route.path[prefix.len..];
        const entry = for (m.resolver.manifest.entries) |item| {
            if (std.mem.eql(u8, path, item.path)) break item;
        } else return error.MissingAsset;
        const name = entry.name;
        const bytes = switch (m.source) {
            .embedded => |list| try embeddedBytes(list, name),
            .directory => |d| read(d.allocator, ctx.io, d.dir, path, m.max_bytes) catch |err| switch (err) {
                error.FileNotFound => {
                    ctx.status = .not_found;
                    return ctx.text("Not found");
                },
                else => return err,
            },
        };
        defer if (m.source == .directory) m.source.directory.allocator.free(bytes);
        if (bytes.len > m.max_bytes) return error.AssetTooLarge;
        const content_type = mime(path) orelse return error.InvalidAssetType;
        const cache = if (std.mem.eql(u8, name, path)) m.revalidate else m.immutable;
        if (m.source == .embedded) {
            if (entry.etag) |tag| {
                const can_vary = entry.gzip != null or entry.br != null;
                if (can_vary) {
                    const enc = bazig.compress.negotiateHead(ctx.head);
                    if (enc == .br) if (entry.br) |b| return ctx.response.sendAssetEncoded(b, content_type, cache, entry.br_etag.?, "br", true);
                    if (enc == .gzip or enc == .br) if (entry.gzip) |g| return ctx.response.sendAssetEncoded(g, content_type, cache, entry.gzip_etag.?, "gzip", true);
                }
                return ctx.response.sendAssetEncoded(bytes, content_type, cache, tag, null, can_vary);
            }
        }
        if (!Manifest.matches(name, path, bytes)) return error.AssetMismatch;
        const hex = digestHex(bytes);
        const gpa = if (m.source == .directory) m.source.directory.allocator else std.heap.page_allocator;
        return sendPossiblyCompressed(gpa, ctx, bytes, content_type, cache, &hex);
    }
};

/// `gpa` briefly holds the compressed copy of a large file, which request memory is too small for.
pub fn sendPossiblyCompressed(gpa: std.mem.Allocator, ctx: *bazig.Context, bytes: Bytes, content_type: Bytes, cache: Bytes, hex: *const [64]u8) !void { // internal
    const paths = @import("paths.zig");
    const want = bytes.len >= 256 and paths.compressible(content_type);
    if (want) {
        const enc = bazig.compress.negotiateHead(ctx.head);
        if (enc != .none) {
            if (bazig.compress.encode(gpa, enc, bytes)) |res| {
                defer res.deinit(gpa);
                if (res.encoding != .none and res.bytes.len < bytes.len) {
                    const ce: Bytes = if (res.encoding == .br) "br" else "gzip";
                    var tag_buf: [74]u8 = undefined;
                    const tag = std.fmt.bufPrint(&tag_buf, "\"{s}-{s}\"", .{ hex, ce }) catch unreachable;
                    return ctx.response.sendAssetEncoded(res.bytes, content_type, cache, tag, ce, true);
                }
            } else |_| {}
        }
    }
    var tag_buf: [66]u8 = undefined;
    const tag = std.fmt.bufPrint(&tag_buf, "\"{s}\"", .{hex}) catch unreachable;
    return ctx.response.sendAssetEncoded(bytes, content_type, cache, tag, null, want);
}
