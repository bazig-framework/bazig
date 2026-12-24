const std = @import("std");
const bazig = @import("bazig");
const openapi = @import("bazig_openapi");
const scalar = @import("bazig_scalar");

const Greeting = struct { hello: []const u8, excited: bool };

pub const show_greeting = bazig.Contract(.{
    .id = "showGreeting",
    .method = .GET,
    .path = "/greetings/:name",
    .summary = "Greet someone",
    .params = struct {
        name: []const u8,

        pub const rules = .{ .name = .{ .max = 40 } };
    },
    .query = struct { excited: bool = false },
    .responses = union(enum) { ok: Greeting },
});

const info: openapi.Info = .{ .title = "Bazig example API", .version = "1.0.0" };

pub fn main(init: std.process.Init) !void {
    var app = try bazig.Application.init(init.gpa, try bazig.Config.fromEnv(init.environ_map));
    defer app.deinit();
    try app.use(maintenance);
    try app.get("/", index);
    try app.get("/hello/:name", hello);
    try app.route(.POST, "/echo", echo);
    try app.get("/stream", stream);
    try app.operation(show_greeting, showGreeting);
    _ = try openapi.serve(&app, info, .{show_greeting}, .{});
    _ = try scalar.register(&app, .{ .title = info.title });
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

fn maintenance(ctx: *bazig.Context) !void {
    if (ctx.header("X-Demo-Maintenance") != null) {
        ctx.status = .service_unavailable;
        return ctx.text("Maintenance");
    }
    try ctx.next();
}

fn index(ctx: *bazig.Context) !void {
    try ctx.text("Hello from Bazig!");
}

fn hello(ctx: *bazig.Context) !void {
    try ctx.json(.{ .hello = ctx.param("name").? });
}

fn showGreeting(_: *bazig.Context, in: show_greeting.Input) !show_greeting.Response {
    return .{ .ok = .{ .hello = in.params.name, .excited = in.query.excited } };
}

fn echo(ctx: *bazig.Context) !void {
    try ctx.text(ctx.body);
}

fn stream(ctx: *bazig.Context) !void {
    try ctx.streamText(writeLines);
}

fn writeLines(_: *bazig.Context, out: *std.Io.Writer) !void {
    for (1..4) |n| {
        try out.print("line {d}\n", .{n});
        try out.flush();
    }
}
