//! Journal's static assets.
const std = @import("std");
const bazig = @import("bazig");
const assets = @import("bazig_assets");

pub const css_name = "css/journal.css";
pub const css = @embedFile("resources/journal.css");
pub const editor_entry = "resources/js/editor.ts";

/// Owns the embedded manifest and, when present, the opened editor bundle directory and parsed Vite
/// manifest.
pub const Assets = struct {
    gpa: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    manifest: assets.Manifest = undefined,
    resolver: assets.Resolver = undefined,
    mount: assets.Mount = undefined,
    editor: ?Editor = null,
    dev_url: ?[]u8 = null,
    vite: ?assets.Vite = null,

    pub const Editor = struct {
        dir: std.Io.Dir,
        manifest: assets.ViteManifest,
        mount: assets.ViteMount = undefined,
    };

    pub fn init(self: *Assets, gpa: std.mem.Allocator, io: std.Io, config: bazig.Config, editor_dir: ?[]const u8, dev_url: ?[]const u8) !void {
        self.* = .{ .gpa = gpa, .io = io };
        self.manifest = try assets.Manifest.init(gpa, &.{.{ .name = css_name, .bytes = css }});
        errdefer self.deinit();
        self.resolver = .{ .manifest = &self.manifest };
        self.mount = .{
            .resolver = self.resolver,
            .source = .{ .embedded = &.{.{ .name = css_name, .bytes = css }} },
        };
        if (dev_url) |url| if (url.len > 0) {
            self.dev_url = try gpa.dupe(u8, url);
        };
        if (editor_dir) |path| if (path.len > 0) try self.loadEditor(path);
        if (assets.Vite.init(config, if (self.editor) |*ed| &ed.manifest else null, self.dev_url)) |vite| {
            self.vite = vite;
        } else |_| {}
    }

    fn loadEditor(self: *Assets, path: []const u8) !void {
        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        errdefer dir.close(self.io);
        var manifest = assets.ViteManifest.load(self.gpa, self.io, dir, assets.ViteManifest.max_bytes) catch |err| switch (err) {
            error.FileNotFound => {
                dir.close(self.io);
                return;
            },
            else => return err,
        };
        errdefer manifest.deinit();
        self.editor = .{ .dir = dir, .manifest = manifest, .mount = undefined };
        if (self.editor) |*ed| {
            ed.mount = .{
                .manifest = &ed.manifest,
                .source = .{ .directory = .{ .dir = ed.dir, .allocator = self.gpa } },
            };
        }
    }

    /// Release every owned manifest, string and directory handle.
    pub fn deinit(self: *Assets) void {
        if (self.dev_url) |url| self.gpa.free(url);
        if (self.editor) |*ed| {
            ed.manifest.deinit();
            ed.dir.close(self.io);
        }
        self.manifest.deinit();
        self.* = undefined;
    }

    pub fn register(
        self: *Assets,
        app: *bazig.Application,
        embedded_handler: *const fn (*bazig.Context) anyerror!void,
        editor_handler: *const fn (*bazig.Context) anyerror!void,
    ) !void {
        try self.mount.register(app, embedded_handler);
        if (self.editor) |*ed| try ed.mount.register(app, editor_handler);
    }

    /// Allocates nothing.
    pub fn editorTags(self: *const Assets, out: *std.Io.Writer) !void {
        const vite = self.vite orelse return;
        try vite.tags(out, &.{editor_entry});
    }

    /// Resolve the embedded stylesheet URL into `buffer`; the slice borrows `buffer`.
    pub fn stylesheet(self: *const Assets, buffer: []u8) ![]const u8 {
        return self.resolver.url(buffer, css_name);
    }
};
