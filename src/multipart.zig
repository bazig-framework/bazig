//! Text fields are copied into request storage.
const std = @import("std");
const Io = std.Io;
const forms = @import("forms.zig");

// Uploads are private to the server user; Windows has no mode bits, so it keeps the defaults.
const private_file: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;
const private_dir: Io.Dir.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;

/// The application copies `temp_dir`.
pub const Limits = struct {
    max_bytes: u64,
    temp_dir: []const u8,
    max_files: usize = 1,
};

pub const Options = struct {
    max_bytes: u64,
    field_bytes: usize,
    temp_dir: []const u8,
    max_files: usize = 1,
};

/// Slices live in request storage.
pub const Upload = struct {
    form: forms.Form,
    file: ?File = null,
    files: []File = &.{},

    /// Delete every file that was not kept via `File.keep`.
    pub fn discard(upload: *Upload, io: Io) void {
        if (upload.files.len > 0) {
            if (upload.file) |*first| {
                if (first.kept) upload.files[0].kept = true;
                if (upload.files[0].kept) first.kept = true;
            }
            for (upload.files) |*f| f.discard(io);
            if (upload.file) |*first| first.kept = true;
        } else if (upload.file) |*first| {
            first.discard(io);
        }
    }
};

pub const File = struct {
    field: []const u8,
    /// Display it escaped and never use it as a path.
    filename: []const u8,
    content_type: []const u8,
    size: u64,
    path: []const u8,
    kept: bool = false,

    pub fn head(file: *const File, io: Io, buffer: []u8) ![]u8 {
        const handle = try Io.Dir.cwd().openFile(io, file.path, .{});
        defer handle.close(io);
        var input: [256]u8 = undefined;
        var reader = handle.reader(io, &input);
        return buffer[0..try reader.interface.readSliceShort(buffer)];
    }

    /// Move the file to `dir`/`name`, which must be on the same volume, and stop the transport from
    /// deleting it.
    pub fn keep(file: *File, io: Io, dir: Io.Dir, name: []const u8) !void {
        try Io.Dir.rename(Io.Dir.cwd(), file.path, dir, name, io);
        file.kept = true;
    }

    pub fn discard(file: *File, io: Io) void {
        if (file.kept) return;
        file.kept = true;
        Io.Dir.cwd().deleteFile(io, file.path) catch |err| std.log.warn("unable to delete upload {s}: {t}", .{ file.path, err });
    }
};

pub fn boundary(content_type: []const u8) ?[]const u8 {
    var params = std.mem.splitScalar(u8, content_type, ';');
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, params.first(), " \t"), "multipart/form-data")) return null;
    while (params.next()) |raw| {
        const param = std.mem.trim(u8, raw, " \t");
        if (param.len < 9 or !std.ascii.eqlIgnoreCase(param[0..9], "boundary=")) continue;
        var value = param[9..];
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
        if (value.len == 0 or value.len > 70 or value[value.len - 1] == ' ') return null;
        for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "'()+_,-./:=? ", c) == null) return null;
        return value;
    }
    return null;
}

/// Parse a body from `reader`, whose buffer must hold at least 128 bytes. `gpa` is normally request
/// storage.
pub fn read(io: Io, gpa: std.mem.Allocator, reader: *Io.Reader, content_type: []const u8, options: Options) !Upload {
    var parser: Parser = try .init(io, gpa, content_type, options);
    errdefer parser.deinit();
    try parser.run(reader);
    return parser.finish();
}

fn createTemp(io: Io, gpa: std.mem.Allocator, temp_dir: []const u8) !struct { Io.File, []const u8 } {
    const cwd = Io.Dir.cwd();
    (try cwd.createDirPathOpen(io, temp_dir, .{ .permissions = private_dir })).close(io);
    var random: [16]u8 = undefined;
    io.random(&random);
    const path = try std.fmt.allocPrint(gpa, "{s}/{x}.part", .{ temp_dir, &random });
    errdefer gpa.free(path);
    return .{ try cwd.createFile(io, path, .{ .exclusive = true, .read = true, .permissions = private_file }), path };
}

/// A private file that disappears when closed. POSIX only: Windows cannot delete an open file.
pub fn unlinkedFile(io: Io, gpa: std.mem.Allocator, temp_dir: []const u8) !Io.File { // internal
    const file, const path = try createTemp(io, gpa, temp_dir);
    defer gpa.free(path);
    errdefer file.close(io);
    try Io.Dir.cwd().deleteFile(io, path);
    return file;
}

/// Resumable: a step that runs out of input consumes nothing.
pub const Parser = struct { // internal
    io: Io,
    gpa: std.mem.Allocator,
    options: Options,
    remaining: u64,
    delimiter_buf: [74]u8 = undefined,
    delimiter_len: usize,
    state: enum { start, boundary, headers, data, epilogue } = .start,
    part: Headers = .{},
    lines: usize = 0,
    sink: Sink = .discard,
    field_bytes: usize = 0,
    fields: std.ArrayList(forms.Field) = .empty,
    files: std.ArrayList(File) = .empty,
    active_file: ?usize = null,

    pub fn init(io: Io, gpa: std.mem.Allocator, content_type: []const u8, options: Options) !Parser { // internal
        const separator = boundary(content_type) orelse return error.UnsupportedMediaType;
        var p: Parser = .{ .io = io, .gpa = gpa, .options = options, .remaining = options.max_bytes, .delimiter_len = separator.len + 4 };
        _ = std.fmt.bufPrint(&p.delimiter_buf, "\r\n--{s}", .{separator}) catch unreachable;
        return p;
    }

    /// Delete an unfinished upload. Fields belong to `gpa`.
    pub fn deinit(p: *Parser) void { // internal
        p.closeSink();
        for (p.files.items) |*file| file.discard(p.io);
        p.files.clearRetainingCapacity();
        p.active_file = null;
    }

    fn closeSink(p: *Parser) void {
        if (p.sink == .file) p.sink.file.close(p.io);
        p.sink = .discard;
        p.active_file = null;
    }

    /// Parse until `reader` has no more input.
    pub fn run(p: *Parser, reader: *Io.Reader) !void { // internal
        while (true) p.step(reader) catch |err| switch (err) {
            error.EndOfStream, error.StreamTooLong => return,
            else => return err,
        };
    }

    /// The caller takes over the files.
    pub fn finish(p: *Parser) !Upload { // internal
        if (p.state != .epilogue) return error.InvalidMultipart;
        const files = p.files.items;
        p.files = .empty;
        p.active_file = null;
        return .{
            .form = .{ .fields = p.fields.items },
            .file = if (files.len > 0) files[0] else null,
            .files = files,
        };
    }

    fn consume(p: *Parser, reader: *Io.Reader, n: usize) !void {
        if (n > p.remaining) return error.TooLarge;
        p.remaining -= n;
        reader.toss(n);
    }

    fn step(p: *Parser, reader: *Io.Reader) !void {
        const delimiter = p.delimiter_buf[0..p.delimiter_len];
        switch (p.state) {
            .start => {
                if (!std.mem.eql(u8, try reader.peek(delimiter.len - 2), delimiter[2..])) return error.InvalidMultipart;
                try p.consume(reader, delimiter.len - 2);
                p.state = .boundary;
            },
            .boundary => {
                const next = try reader.peek(2);
                const last = std.mem.eql(u8, next, "--");
                if (!last and !std.mem.eql(u8, next, "\r\n")) return error.InvalidMultipart;
                try p.consume(reader, 2);
                p.part = .{};
                p.lines = 0;
                p.state = if (last) .epilogue else .headers;
            },
            .headers => try p.header(reader),
            .data => {
                const available = try reader.peekGreedy(1);
                if (std.mem.find(u8, available, delimiter)) |end| {
                    try p.write(available[0..end]);
                    try p.consume(reader, end + delimiter.len);
                    try p.endPart();
                } else if (available.len >= delimiter.len) {
                    const n = available.len - (delimiter.len - 1);
                    try p.write(available[0..n]);
                    try p.consume(reader, n);
                } else try reader.fillMore();
            },
            .epilogue => try p.consume(reader, (try reader.peekGreedy(1)).len),
        }
    }

    const Headers = struct { name: ?[]const u8 = null, filename: ?[]const u8 = null, content_type: ?[]const u8 = null };

    fn header(p: *Parser, reader: *Io.Reader) !void {
        const line = try reader.peekDelimiterInclusive('\n');
        if (line.len < 2 or line[line.len - 2] != '\r') return error.InvalidMultipart;
        const content = line[0 .. line.len - 2];
        if (content.len == 0) {
            try p.consume(reader, line.len);
            return p.beginPart();
        }
        p.lines += 1;
        if (p.lines == 9) return error.InvalidMultipart;
        const colon = std.mem.findScalar(u8, content, ':') orelse return error.InvalidMultipart;
        const name = std.mem.trim(u8, content[0..colon], " \t");
        const value = std.mem.trim(u8, content[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-disposition")) {
            try p.disposition(value, &p.part);
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            if (value.len > 255) return error.InvalidMultipart;
            p.part.content_type = try p.gpa.dupe(u8, value);
        }
        try p.consume(reader, line.len);
    }

    fn disposition(p: *Parser, value: []const u8, result: *Headers) !void {
        var rest = value;
        const kind_end = std.mem.findScalar(u8, rest, ';') orelse rest.len;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, rest[0..kind_end], " \t"), "form-data")) return error.InvalidMultipart;
        rest = rest[kind_end..];
        while (rest.len > 0) {
            rest = std.mem.trimStart(u8, rest, "; \t");
            if (rest.len == 0) break;
            const eq = std.mem.findScalar(u8, rest, '=') orelse return error.InvalidMultipart;
            const key = std.mem.trim(u8, rest[0..eq], " \t");
            rest = rest[eq + 1 ..];
            var text: std.ArrayList(u8) = .empty;
            if (rest.len > 0 and rest[0] == '"') {
                var k: usize = 1;
                while (k < rest.len and rest[k] != '"') : (k += 1) {
                    if (rest[k] == '\\' and k + 1 < rest.len) k += 1;
                    try text.append(p.gpa, rest[k]);
                }
                if (k >= rest.len) return error.InvalidMultipart;
                rest = rest[k + 1 ..];
            } else {
                const end = std.mem.findScalar(u8, rest, ';') orelse rest.len;
                try text.appendSlice(p.gpa, std.mem.trim(u8, rest[0..end], " \t"));
                rest = rest[end..];
            }
            if (!valid(text.items)) return error.InvalidMultipart;
            if (std.ascii.eqlIgnoreCase(key, "name")) result.name = text.items;
            if (std.ascii.eqlIgnoreCase(key, "filename")) result.filename = text.items;
        }
    }

    fn beginPart(p: *Parser) !void {
        const name = p.part.name orelse return error.InvalidMultipart;
        if (name.len == 0) return error.InvalidMultipart;
        p.state = .data;
        if (p.part.filename) |filename| {
            if (filename.len == 0) return;
            if (p.files.items.len >= p.options.max_files) return error.TooManyFiles;
            const handle, const path = try createTemp(p.io, p.gpa, p.options.temp_dir);
            errdefer {
                handle.close(p.io);
                Io.Dir.cwd().deleteFile(p.io, path) catch {};
            }
            try p.files.append(p.gpa, .{
                .field = name,
                .filename = filename,
                .content_type = p.part.content_type orelse "application/octet-stream",
                .size = 0,
                .path = path,
            });
            p.sink = .{ .file = handle };
            p.active_file = p.files.items.len - 1;
            return;
        }
        if (p.fields.items.len == forms.max_fields) return error.TooManyFields;
        p.sink = .{ .field = .empty };
    }

    fn endPart(p: *Parser) !void {
        if (p.sink == .field) {
            const value = p.sink.field.items;
            if (!valid(value)) return error.InvalidMultipart;
            try p.fields.append(p.gpa, .{ .key = p.part.name.?, .value = value });
        }
        p.closeSink();
        p.state = .boundary;
    }

    const Sink = union(enum) { discard, field: std.ArrayList(u8), file: Io.File };

    fn write(p: *Parser, bytes: []const u8) !void {
        if (bytes.len > p.remaining) return error.TooLarge;
        switch (p.sink) {
            .discard => {},
            .field => |*list| {
                p.field_bytes += bytes.len;
                if (p.field_bytes > p.options.field_bytes) return error.TooLarge;
                try list.appendSlice(p.gpa, bytes);
            },
            .file => |handle| {
                const file = &p.files.items[p.active_file.?];
                try handle.writePositionalAll(p.io, bytes, file.size);
                file.size += bytes.len;
            },
        }
    }
};

fn valid(text: []const u8) bool {
    return std.unicode.utf8ValidateSlice(text) and std.mem.findScalar(u8, text, 0) == null;
}
