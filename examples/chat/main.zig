const std = @import("std");
const bazig = @import("bazig");
const websocket = bazig.websocket;

pub fn main(init: std.process.Init) !void {
    var room: Room = .{ .io = init.io, .gpa = init.gpa };
    defer room.sockets.deinit(init.gpa);
    var app = try bazig.Application.init(init.gpa, try bazig.Config.fromEnv(init.environ_map));
    defer app.deinit();
    try app.provide(&room);
    try app.get("/", page);
    try app.websocket("/chat", "chat", .{ .max_sockets = 100, .max_message = 1024 }, chat);
    app.finalize();

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    var output: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &output);
    try stdout.interface.print("http://{f}\n", .{server.address()});
    try stdout.interface.flush();

    var buffer: [64]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    _ = input.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
}

/// Bazig owns the connections; the application owns the list of handles.
const Room = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    sockets: std.ArrayList(websocket.Socket) = .empty,

    fn join(room: *Room, socket: websocket.Socket) !void {
        try room.mutex.lock(room.io);
        defer room.mutex.unlock(room.io);
        try room.sockets.append(room.gpa, socket);
    }

    fn receive(room: *Room, _: websocket.Socket, message: websocket.Message) !void {
        try room.mutex.lock(room.io);
        defer room.mutex.unlock(room.io);
        // `leave` removes closed sockets; a client that is too far behind misses the message.
        for (room.sockets.items) |socket| socket.send(message.kind, message.data) catch {};
    }

    fn leave(room: *Room, socket: websocket.Socket) void {
        room.mutex.lockUncancelable(room.io);
        defer room.mutex.unlock(room.io);
        for (room.sockets.items, 0..) |other, i| if (std.meta.eql(other, socket)) {
            _ = room.sockets.swapRemove(i);
            return;
        };
    }
};

fn chat(ctx: *bazig.Context) !void {
    const room = try ctx.service(Room);
    const socket = try ctx.websocket(room, .{ .message = Room.receive, .close = Room.leave }) orelse return;
    try room.join(socket);
}

fn page(ctx: *bazig.Context) !void {
    try ctx.html(
        \\<!doctype html>
        \\<html lang="en">
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width">
        \\<title>Bazig chat</title>
        \\<h1>Bazig chat</h1>
        \\<p id="status" role="status">Connecting</p>
        \\<ul id="messages" aria-live="polite"></ul>
        \\<form><label>Message <input name="text" maxlength="200" autocomplete="off" required></label> <button>Send</button></form>
        \\<script>
        \\const socket = new WebSocket(location.origin.replace(/^http/, "ws") + "/chat");
        \\const status = document.getElementById("status");
        \\socket.onopen = () => { status.textContent = "Connected"; };
        \\socket.onclose = () => { status.textContent = "Disconnected"; };
        \\socket.onmessage = (event) => {
        \\  const item = document.createElement("li");
        \\  item.textContent = event.data;
        \\  document.getElementById("messages").append(item);
        \\};
        \\document.forms[0].onsubmit = (event) => {
        \\  event.preventDefault();
        \\  const input = event.target.elements.text;
        \\  socket.send(input.value);
        \\  input.value = "";
        \\};
        \\</script>
        \\</html>
    );
}
