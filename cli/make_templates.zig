const std = @import("std");
const queue = @import("bazig_queue");
const events = @import("bazig_events");
const mail = @import("bazig_mail");
const notifications = @import("bazig_notifications");
const scheduler = @import("bazig_scheduler");
const job = @import("templates/make/job.zig");
const event = @import("templates/make/event.zig");
const listener = @import("templates/make/listener.zig");
const mailable = @import("templates/make/mail.zig");
const notification = @import("templates/make/notification.zig");
const command = @import("templates/make/command.zig");
const task = @import("templates/make/task.zig");

test "job template satisfies the queue registry" {
    _ = queue.Registry(.{job});
}

test "listener template handles an event through the bus" {
    var l: listener.Sample = .{};
    const entry = events.Bus(listener.Event).Listener.sync(&l, .{});
    try entry.call(entry.ptr, .{ .record_id = 1 }, .{});
    _ = event.Sample{ .record_id = 1 };
}

test "mail and notification templates satisfy their contracts" {
    _ = mail.Job(mailable.Sample);
    const n: notification.Sample = .{ .title = "x" };
    _ = notifications.Job(notification.Sample);
    _ = mail.Job(@TypeOf(n.toMail(.{ .id = 1 })));
}

test "command and task templates fit the scheduler" {
    const f: *const fn (*scheduler.Context, []const []const u8) anyerror!void = command.run;
    _ = f;
    const t: scheduler.Task = task.task;
    try std.testing.expectEqualStrings("sample", t.name);
}
