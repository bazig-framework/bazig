//! bazig-openapi openapi write PATH replace PATH atomically bazig-openapi openapi check PATH exit 1
//! when PATH is missing or differs bazig-openapi client write PATH the same for the TypeScript
//! Fetch client bazig-openapi client check PATH bazig-openapi diff PATH exit 1 when the contracts
//! break the document at PATH
const std = @import("std");
const openapi = @import("bazig_openapi");
const api = @import("contracts").openapi;

const info = info: {
    var out: openapi.Info = .{ .title = "", .version = "" };
    for (@typeInfo(@TypeOf(api.info)).@"struct".field_names) |name| @field(out, name) = @field(api.info, name);
    break :info out;
};

const Output = enum { openapi, client };
const Mode = enum { write, check };

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 3 and std.mem.eql(u8, args[1], "diff")) return diff(init, args[2]);
    const output = if (args.len == 4) std.meta.stringToEnum(Output, args[1]) else null;
    const mode = if (args.len == 4) std.meta.stringToEnum(Mode, args[2]) else null;
    if (output == null or mode == null) {
        std.debug.print("usage: bazig-openapi openapi|client write|check PATH, or bazig-openapi diff PATH\n", .{});
        return 2;
    }
    const path = args[3];
    const command = if (output.? == .openapi) "openapi:generate" else "client:generate";
    var doc: std.Io.Writer.Allocating = .init(init.gpa);
    defer doc.deinit();
    render(init.gpa, &doc.writer, output.?) catch |err| {
        std.debug.print("bazig-openapi: {t}\n", .{err});
        return 1;
    };
    const fresh = doc.written();
    switch (mode.?) {
        .write => {
            var tmp = try std.Io.Dir.cwd().createFileAtomic(init.io, path, .{ .replace = true, .make_path = true });
            defer tmp.deinit(init.io);
            try tmp.file.writeStreamingAll(init.io, fresh);
            try tmp.replace(init.io);
            std.debug.print("Wrote {s}\n", .{path});
        },
        .check => {
            const current = std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(64 << 20)) catch |err| switch (err) {
                error.FileNotFound => {
                    std.debug.print("{s} is missing; run `bazig {s}`\n", .{ path, command });
                    return 1;
                },
                else => return err,
            };
            defer init.gpa.free(current);
            var stored = std.ArrayList(u8).empty;
            defer stored.deinit(init.gpa);
            for (current) |c| if (c != '\r') try stored.append(init.gpa, c);
            if (!std.mem.eql(u8, stored.items, fresh)) {
                std.debug.print("{s} is stale; run `bazig {s}`\n", .{ path, command });
                return 1;
            }
            std.debug.print("{s} is up to date\n", .{path});
        },
    }
    return 0;
}

fn render(gpa: std.mem.Allocator, out: *std.Io.Writer, output: Output) !void {
    switch (output) {
        .openapi => try openapi.write(gpa, out, info, api.contracts),
        .client => try openapi.writeClient(out, api.contracts),
    }
}

fn diff(init: std.process.Init, path: []const u8) !u8 {
    const gpa = init.gpa;
    const stored = std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("{s} is missing; nothing to compare against\n", .{path});
            return 1;
        },
        else => return err,
    };
    defer gpa.free(stored);
    var doc: std.Io.Writer.Allocating = .init(gpa);
    defer doc.deinit();
    render(gpa, &doc.writer, .openapi) catch |err| {
        std.debug.print("bazig-openapi: {t}\n", .{err});
        return 1;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var report: std.Io.Writer.Allocating = .init(gpa);
    defer report.deinit();
    const breaking = openapi.diff(arena.allocator(), stored, doc.written(), &report.writer) catch |err| switch (err) {
        error.InvalidDocument => {
            std.debug.print("{s} is not an OpenAPI document\n", .{path});
            return 1;
        },
        else => return err,
    };
    std.debug.print("{s}", .{report.written()});
    if (breaking == 0) {
        std.debug.print("No breaking changes against {s}\n", .{path});
        return 0;
    }
    std.debug.print("{d} breaking change{s} against {s}\n", .{ breaking, if (breaking == 1) "" else "s", path });
    return 1;
}
