const std = @import("std");
const notifications = @import("bazig_notifications");

pub const Sample = struct {
    title: []const u8,

    pub const id = "sample";
    pub const via = [_][]const u8{"mail"};

    pub fn toMail(self: Sample, _: notifications.Recipient) Mail {
        return .{ .title = self.title };
    }
};

const Mail = struct {
    title: []const u8,

    pub const id = "sample.mail";

    pub fn subject(self: Mail, w: *std.Io.Writer) !void {
        try w.writeAll(self.title);
    }

    pub fn text(self: Mail, w: *std.Io.Writer) !void {
        try w.print("{s}\n", .{self.title});
    }
};
