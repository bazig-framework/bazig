const std = @import("std");

pub const Sample = struct {
    name: []const u8,

    pub const id = "sample";

    pub fn subject(self: Sample, w: *std.Io.Writer) !void {
        try w.print("Hello {s}", .{self.name});
    }

    pub fn text(self: Sample, w: *std.Io.Writer) !void {
        try w.print("Hello {s},\n", .{self.name});
    }
};
