//! Sniff image formats, read bounded pixel dimensions and generate responsive variants
//! using an external image processor (`vipsthumbnail`, `ffmpeg` or `magick`) without
//! linking native C image libraries. Metadata (EXIF/GPS) is stripped and EXIF orientation
//! is applied by default.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const storage = @import("root.zig");
const Disk = storage.Disk;
const Key = []const u8;

pub const Format = enum {
    jpeg,
    png,
    webp,
    gif,

    pub fn extension(f: Format) []const u8 {
        return switch (f) {
            .jpeg => "jpg",
            .png => "png",
            .webp => "webp",
            .gif => "gif",
        };
    }

    pub fn contentType(f: Format) []const u8 {
        return switch (f) {
            .jpeg => "image/jpeg",
            .png => "image/png",
            .webp => "image/webp",
            .gif => "image/gif",
        };
    }
};

pub const OutputFormat = enum {
    webp,
    jpeg,
    png,

    pub fn extension(f: OutputFormat) []const u8 {
        return switch (f) {
            .webp => "webp",
            .jpeg => "jpg",
            .png => "png",
        };
    }

    pub fn contentType(f: OutputFormat) []const u8 {
        return switch (f) {
            .webp => "image/webp",
            .jpeg => "image/jpeg",
            .png => "image/png",
        };
    }

    fn matches(f: OutputFormat, actual: Format) bool {
        return switch (f) {
            .webp => actual == .webp,
            .jpeg => actual == .jpeg,
            .png => actual == .png,
        };
    }
};

pub const Dimensions = struct {
    width: u32,
    height: u32,
};

pub const Tool = enum {
    vipsthumbnail,
    ffmpeg,
    magick,
};

/// All slices and handles are borrowed for the duration of `runFn`.
pub const ResizeRequest = struct {
    work_dir: Io.Dir,
    input_name: []const u8,
    output_name: []const u8,
    /// Upper bound for the output width. It can exceed the source width when EXIF rotation may
    /// swap the sides, so never upscale to reach it.
    width: u32,
    format: OutputFormat,
    quality: u8,
    strip_metadata: bool,
    auto_rotate: bool,
};

/// Borrowed runner override for custom commands or tests.
pub const Runner = struct {
    ptr: *anyopaque,
    runFn: *const fn (*anyopaque, Allocator, Io, ResizeRequest) anyerror!void,
};

pub const Options = struct {
    tool: Tool = .vipsthumbnail,
    /// Optional executable name or path override.
    binary: ?[]const u8 = null,
    format: OutputFormat = .webp,
    quality: u8 = 82,
    /// Strip EXIF/GPS/IPTC/XMP metadata by default so phone photos do not leak coordinates.
    strip_metadata: bool = true,
    /// Apply EXIF orientation by default before stripping metadata.
    auto_rotate: bool = true,
    max_source_bytes: usize = 20 * 1024 * 1024,
    max_variant_bytes: usize = 10 * 1024 * 1024,
    max_dimension: u32 = 16384,
    timeout_ms: u32 = 30_000,
    /// Optional custom runner (takes precedence over `tool` when set).
    runner: ?Runner = null,
    /// Complete environment for the child process. When null, `ffmpeg` and `magick` inherit the
    /// parent's. Outside Windows, `vipsthumbnail` then gets only `VIPS_BLOCK_UNTRUSTED=1`, so pass
    /// a map if it needs others such as `LD_LIBRARY_PATH`. On Windows it inherits the parent's,
    /// and only a map given here gains `VIPS_BLOCK_UNTRUSTED=1`.
    environ: ?*const std.process.Environ.Map = null,
};

pub const Variant = struct {
    key: []u8,
    width: u32,
    height: u32,
    bytes: u64,
    format: OutputFormat,
};

/// Caller owns `variants` and each `variant.key`; call `deinit(gpa)`.
pub const Result = struct {
    source_format: Format,
    /// Stored pixels before EXIF rotation, so a portrait photo can report landscape sides. Take
    /// the displayed aspect ratio from a variant.
    source_width: u32,
    source_height: u32,
    variants: []Variant,

    pub fn deinit(self: *Result, gpa: Allocator) void {
        for (self.variants) |v| gpa.free(v.key);
        gpa.free(self.variants);
        self.* = undefined;
    }
};

pub const ProcessPayload = struct {
    id: i64 = 0,
    source_key: []const u8,
    output_prefix: []const u8,
    widths: []const u32,
};

/// Sniff JPEG, PNG, WebP or GIF from leading magic bytes. Never trust client MIME headers.
pub fn sniff(head: []const u8) ?Format {
    if (std.mem.startsWith(u8, head, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, head, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, head, "GIF87a") or std.mem.startsWith(u8, head, "GIF89a")) return .gif;
    if (head.len >= 12 and std.mem.eql(u8, head[0..4], "RIFF") and std.mem.eql(u8, head[8..12], "WEBP")) return .webp;
    return null;
}

/// Read pixel dimensions from JPEG, PNG, WebP or GIF bytes without decoding pixels.
pub fn dimensions(bytes: []const u8) ?Dimensions {
    const fmt = sniff(bytes) orelse return null;
    const dims: Dimensions = switch (fmt) {
        .png => pngDimensions(bytes) orelse return null,
        .gif => gifDimensions(bytes) orelse return null,
        .webp => webpDimensions(bytes) orelse return null,
        .jpeg => jpegDimensions(bytes) orelse return null,
    };
    if (dims.width == 0 or dims.height == 0) return null;
    return dims;
}

fn pngDimensions(bytes: []const u8) ?Dimensions {
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    return .{
        .width = std.mem.readInt(u32, bytes[16..20], .big),
        .height = std.mem.readInt(u32, bytes[20..24], .big),
    };
}

fn gifDimensions(bytes: []const u8) ?Dimensions {
    if (bytes.len < 10) return null;
    return .{
        .width = std.mem.readInt(u16, bytes[6..8], .little),
        .height = std.mem.readInt(u16, bytes[8..10], .little),
    };
}

fn webpDimensions(bytes: []const u8) ?Dimensions {
    if (bytes.len < 20) return null;
    const fourcc = bytes[12..16];
    if (std.mem.eql(u8, fourcc, "VP8 ")) {
        if (bytes.len < 30) return null;
        if (bytes[23] != 0x9d or bytes[24] != 0x01 or bytes[25] != 0x2a) return null;
        return .{
            .width = std.mem.readInt(u16, bytes[26..28], .little) & 0x3fff,
            .height = std.mem.readInt(u16, bytes[28..30], .little) & 0x3fff,
        };
    }
    if (std.mem.eql(u8, fourcc, "VP8L")) {
        if (bytes.len < 25 or bytes[20] != 0x2f) return null;
        const bits = std.mem.readInt(u32, bytes[21..25], .little);
        return .{
            .width = (bits & 0x3fff) + 1,
            .height = ((bits >> 14) & 0x3fff) + 1,
        };
    }
    if (std.mem.eql(u8, fourcc, "VP8X")) {
        if (bytes.len < 30) return null;
        const w = @as(u32, bytes[24]) | (@as(u32, bytes[25]) << 8) | (@as(u32, bytes[26]) << 16);
        const h = @as(u32, bytes[27]) | (@as(u32, bytes[28]) << 8) | (@as(u32, bytes[29]) << 16);
        return .{ .width = w + 1, .height = h + 1 };
    }
    return null;
}

fn jpegDimensions(bytes: []const u8) ?Dimensions {
    var pos: usize = 2;
    while (pos + 1 < bytes.len) {
        if (bytes[pos] != 0xff) return null;
        while (pos < bytes.len and bytes[pos] == 0xff) pos += 1;
        if (pos >= bytes.len) return null;
        const marker = bytes[pos];
        pos += 1;
        if (marker == 0x00 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd8)) continue;
        if (marker == 0xd9 or marker == 0xda) return null;
        if (pos + 2 > bytes.len) return null;
        const seg_len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (seg_len < 2 or pos + seg_len > bytes.len) return null;
        const is_sof = marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc;
        if (is_sof) {
            if (seg_len < 7) return null;
            return .{
                .height = std.mem.readInt(u16, bytes[pos + 3 ..][0..2], .big),
                .width = std.mem.readInt(u16, bytes[pos + 5 ..][0..2], .big),
            };
        }
        pos += seg_len;
    }
    return null;
}

/// Process `source_key` on `disk` into responsive variants stored under
/// `<output_prefix>/w<width>.<ext>`. Never upscales past the source width, strips metadata
/// and applies EXIF orientation by default. If any step fails, removes temporary files and the
/// variants this call created; keys that already existed keep their old or replaced content.
pub fn process(
    gpa: Allocator,
    io: Io,
    disk: Disk,
    work_dir: Io.Dir,
    source_key: Key,
    output_prefix: Key,
    widths: []const u32,
    options: Options,
) !Result {
    try storage.validateKey(source_key);
    try storage.validateKey(output_prefix);
    if (widths.len == 0 or widths.len > 16 or options.quality == 0 or options.quality > 100 or
        options.max_dimension == 0 or options.max_source_bytes == 0 or options.max_variant_bytes == 0)
        return error.InvalidOptions;

    var sorted: [16]u32 = undefined;
    for (widths, 0..) |w, i| {
        if (w == 0 or w > options.max_dimension) return error.InvalidOptions;
        sorted[i] = w;
    }
    std.mem.sort(u32, sorted[0..widths.len], {}, std.sort.asc(u32));

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const token = std.fmt.bytesToHex(rand_bytes, .lower);

    var raw_name_buf: [32]u8 = undefined;
    const raw_name = std.fmt.bufPrint(&raw_name_buf, "src_{s}.tmp", .{token}) catch unreachable;
    var input_name_buf: [32]u8 = undefined;
    var active_input: []const u8 = raw_name;
    var has_input = false;
    defer if (has_input) work_dir.deleteFile(io, active_input) catch {};

    const source_size: usize = blk: {
        var file = try work_dir.createFile(io, raw_name, .{ .exclusive = true });
        has_input = true;
        errdefer file.close(io);
        var buf: [16384]u8 = undefined;
        var writer = file.writer(io, &buf);
        const written = disk.readStream(source_key, &writer.interface, .{ .max_bytes = options.max_source_bytes }) catch |err| switch (err) {
            error.WriteFailed => return writer.err orelse err,
            else => return err,
        };
        writer.interface.flush() catch |err| return writer.err orelse err;
        file.close(io);
        break :blk @intCast(written);
    };

    const src_format, const src_dims = blk: {
        // JPEG metadata of any size can precede the dimensions, so read the whole bounded source.
        const source = try gpa.alloc(u8, source_size);
        defer gpa.free(source);
        var file = try work_dir.openFile(io, raw_name, .{});
        defer file.close(io);
        if (try file.readPositionalAll(io, source, 0) != source.len) return error.InvalidImage;
        const format = sniff(source) orelse return error.UnsupportedImage;
        break :blk .{ format, dimensions(source) orelse return error.InvalidImage };
    };
    if (src_dims.width > options.max_dimension or src_dims.height > options.max_dimension)
        return error.ImageTooLarge;

    const input_name = std.fmt.bufPrint(&input_name_buf, "src_{s}.{s}", .{ token, src_format.extension() }) catch unreachable;
    try Io.Dir.rename(work_dir, raw_name, work_dir, input_name, io);
    active_input = input_name;

    const max_side = if (options.auto_rotate) @max(src_dims.width, src_dims.height) else src_dims.width;
    var targets: [16]u32 = undefined;
    var target_count: usize = 0;
    for (sorted[0..widths.len]) |w| {
        const clamped = @min(w, max_side);
        if (target_count == 0 or targets[target_count - 1] != clamped) {
            targets[target_count] = clamped;
            target_count += 1;
        }
    }

    var variants: std.ArrayList(Variant) = .empty;
    var created: [16]bool = undefined;
    errdefer {
        for (variants.items, 0..) |v, i| {
            if (created[i]) disk.delete(v.key) catch {};
            gpa.free(v.key);
        }
        variants.deinit(gpa);
    }

    for (targets[0..target_count], 0..) |target_w, idx| {
        try io.checkCancel();
        var out_name_buf: [48]u8 = undefined;
        const out_name = std.fmt.bufPrint(&out_name_buf, "var_{s}_{d}.{s}", .{ token, idx, options.format.extension() }) catch unreachable;
        defer work_dir.deleteFile(io, out_name) catch {};

        const req: ResizeRequest = .{
            .work_dir = work_dir,
            .input_name = input_name,
            .output_name = out_name,
            .width = target_w,
            .format = options.format,
            .quality = options.quality,
            .strip_metadata = options.strip_metadata,
            .auto_rotate = options.auto_rotate,
        };
        if (options.runner) |r| {
            try r.runFn(r.ptr, gpa, io, req);
        } else {
            try runExternal(gpa, io, options, req);
        }

        const out_bytes = readBounded(gpa, io, work_dir, out_name, options.max_variant_bytes) catch |err| switch (err) {
            error.FileNotFound => return error.ImageProcessorFailed,
            else => return err,
        };
        defer gpa.free(out_bytes);

        const out_fmt = sniff(out_bytes) orelse return error.InvalidImage;
        if (!options.format.matches(out_fmt)) return error.InvalidImage;
        const out_dims = dimensions(out_bytes) orelse return error.InvalidImage;
        if (out_dims.width > options.max_dimension or out_dims.height > options.max_dimension)
            return error.ImageTooLarge;

        const key = try std.fmt.allocPrint(gpa, "{s}/w{d}.{s}", .{ output_prefix, out_dims.width, options.format.extension() });
        errdefer gpa.free(key);
        try storage.validateKey(key);

        var duplicate = false;
        for (variants.items) |existing| {
            if (std.mem.eql(u8, existing.key, key)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            gpa.free(key);
            continue;
        }

        // When unsure, assume an earlier run published the key and never delete it.
        const is_new = if (disk.exists(key)) |found| !found else |err| switch (err) {
            error.Canceled => return err,
            else => false,
        };
        created[variants.items.len] = is_new;
        try disk.put(key, out_bytes);
        errdefer if (is_new) disk.delete(key) catch {};
        try variants.append(gpa, .{
            .key = key,
            .width = out_dims.width,
            .height = out_dims.height,
            .bytes = out_bytes.len,
            .format = options.format,
        });
    }

    return .{
        .source_format = src_format,
        .source_width = src_dims.width,
        .source_height = src_dims.height,
        .variants = try variants.toOwnedSlice(gpa),
    };
}

fn readBounded(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, max_bytes: usize) ![]u8 {
    var file = try dir.openFile(io, name, .{});
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.InvalidImage;
    if (st.size == 0 or st.size > max_bytes) return error.TooLarge;
    const buf = try gpa.alloc(u8, @intCast(st.size));
    errdefer gpa.free(buf);
    if (try file.readPositionalAll(io, buf, 0) != buf.len) return error.InvalidImage;
    return buf;
}

fn runExternal(gpa: Allocator, io: Io, options: Options, req: ResizeRequest) !void {
    var argv_buf: [16][]const u8 = undefined;
    var argc: usize = 0;

    var size_buf: [48]u8 = undefined;
    var out_buf: [96]u8 = undefined;
    var vf_buf: [96]u8 = undefined;
    var qual_buf: [16]u8 = undefined;

    var owned_env: ?std.process.Environ.Map = null;
    defer if (owned_env) |*m| m.deinit();
    var env_ptr: ?*const std.process.Environ.Map = options.environ;

    switch (options.tool) {
        .vipsthumbnail => {
            argv_buf[argc] = options.binary orelse "vipsthumbnail";
            argc += 1;
            argv_buf[argc] = req.input_name;
            argc += 1;
            argv_buf[argc] = "--size";
            argc += 1;
            argv_buf[argc] = std.fmt.bufPrint(&size_buf, "{d}x10000000>", .{req.width}) catch unreachable;
            argc += 1;
            if (!req.auto_rotate) {
                argv_buf[argc] = "--no-rotate";
                argc += 1;
            }
            if (req.strip_metadata) {
                // Stripping drops the ICC profile, so convert wide-gamut pixels to sRGB first.
                argv_buf[argc] = "--eprofile";
                argc += 1;
                argv_buf[argc] = "srgb";
                argc += 1;
            }
            argv_buf[argc] = "-o";
            argc += 1;
            argv_buf[argc] = switch (req.format) {
                .webp, .jpeg => if (req.strip_metadata)
                    std.fmt.bufPrint(&out_buf, "{s}[Q={d},strip]", .{ req.output_name, req.quality }) catch unreachable
                else
                    std.fmt.bufPrint(&out_buf, "{s}[Q={d}]", .{ req.output_name, req.quality }) catch unreachable,
                .png => if (req.strip_metadata)
                    std.fmt.bufPrint(&out_buf, "{s}[strip]", .{req.output_name}) catch unreachable
                else
                    req.output_name,
            };
            argc += 1;

            if (builtin.os.tag != .windows or options.environ != null) {
                var map = if (options.environ) |src| try src.clone(gpa) else std.process.Environ.Map.init(gpa);
                errdefer map.deinit();
                try map.put("VIPS_BLOCK_UNTRUSTED", "1");
                owned_env = map;
                env_ptr = &owned_env.?;
            }
        },
        .ffmpeg => {
            argv_buf[argc] = options.binary orelse "ffmpeg";
            argc += 1;
            argv_buf[argc] = "-y";
            argc += 1;
            argv_buf[argc] = "-v";
            argc += 1;
            argv_buf[argc] = "error";
            argc += 1;
            if (!req.auto_rotate) {
                argv_buf[argc] = "-noautorotate";
                argc += 1;
            }
            argv_buf[argc] = "-i";
            argc += 1;
            argv_buf[argc] = req.input_name;
            argc += 1;
            argv_buf[argc] = "-vf";
            argc += 1;
            // FFmpeg carries EXIF as frame side data, which `-map_metadata -1` does not remove.
            const strip_filter = if (req.strip_metadata) ",sidedata=mode=delete" else "";
            argv_buf[argc] = std.fmt.bufPrint(&vf_buf, "scale='min({d},iw)':'max(1,round(ow/a))'{s}", .{ req.width, strip_filter }) catch unreachable;
            argc += 1;
            if (req.strip_metadata) {
                argv_buf[argc] = "-map_metadata";
                argc += 1;
                argv_buf[argc] = "-1";
                argc += 1;
            }
            argv_buf[argc] = "-frames:v";
            argc += 1;
            argv_buf[argc] = "1";
            argc += 1;
            switch (req.format) {
                .webp => {
                    argv_buf[argc] = "-quality";
                    argc += 1;
                    argv_buf[argc] = std.fmt.bufPrint(&qual_buf, "{d}", .{req.quality}) catch unreachable;
                    argc += 1;
                },
                .jpeg => {
                    const qv: u32 = 2 + (@as(u32, 100 - req.quality) * 29) / 99;
                    argv_buf[argc] = "-q:v";
                    argc += 1;
                    argv_buf[argc] = std.fmt.bufPrint(&qual_buf, "{d}", .{qv}) catch unreachable;
                    argc += 1;
                },
                .png => {},
            }
            argv_buf[argc] = req.output_name;
            argc += 1;
        },
        .magick => {
            argv_buf[argc] = options.binary orelse "magick";
            argc += 1;
            // First frame only: an animated source would write one numbered file per frame.
            argv_buf[argc] = std.fmt.bufPrint(&out_buf, "{s}[0]", .{req.input_name}) catch unreachable;
            argc += 1;
            if (req.auto_rotate) {
                argv_buf[argc] = "-auto-orient";
                argc += 1;
            }
            if (req.strip_metadata) {
                argv_buf[argc] = "-strip";
                argc += 1;
            }
            argv_buf[argc] = "-resize";
            argc += 1;
            argv_buf[argc] = std.fmt.bufPrint(&size_buf, "{d}x>", .{req.width}) catch unreachable;
            argc += 1;
            argv_buf[argc] = "-quality";
            argc += 1;
            argv_buf[argc] = std.fmt.bufPrint(&qual_buf, "{d}", .{req.quality}) catch unreachable;
            argc += 1;
            argv_buf[argc] = req.output_name;
            argc += 1;
        },
    }

    const res = try std.process.run(gpa, io, .{
        .argv = argv_buf[0..argc],
        .cwd = .{ .dir = req.work_dir },
        .environ_map = env_ptr,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(options.timeout_ms), .clock = .awake } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (!res.term.success()) return error.ImageProcessorFailed;
}

/// Build a `photo.process` queue job compatible with `bazig_queue.Registry`.
/// `State` must provide `.gpa` (`std.mem.Allocator`), `.disk` (`storage.Disk`), `.work_dir`
/// (`std.Io.Dir`) and `.options` (`images.Options`). Image bytes use `.gpa`, because the worker's
/// job allocator holds only `execution_bytes` (64 KiB by default). `.gpa` must be thread-safe if
/// workers share it. When `on_ready` is non-null, it runs with the generated variants before
/// `Result` is freed so the application can persist dimensions and notify connected clients.
pub fn Job(
    comptime QueueContext: type,
    comptime State: type,
    comptime on_ready: ?*const fn (QueueContext, ProcessPayload, *const Result) anyerror!void,
) type {
    return struct {
        pub const id = "photo.process";
        pub const version = 1;
        pub const Payload = ProcessPayload;

        pub fn handle(ctx: QueueContext, payload: Payload) anyerror!void {
            const s = ctx.state(State);
            var result = try process(
                s.gpa,
                ctx.io,
                s.disk,
                s.work_dir,
                payload.source_key,
                payload.output_prefix,
                payload.widths,
                s.options,
            );
            defer result.deinit(s.gpa);
            if (on_ready) |cb| try cb(ctx, payload, &result);
        }
    };
}
