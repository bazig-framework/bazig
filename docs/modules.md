# Third-party modules

A third-party Bazig module is a Zig package that adds routes, middleware or services to an application.

## Package layout

A package `bazig_NAME` exports one module, `bazig_NAME`, and does **not** import `bazig` in its `build.zig`. The application hands the module its own framework:

```zig
// application build.zig
const bazig = b.dependency("bazig", .{ .target = target, .optimize = optimize }).module("bazig");
const hello = b.dependency("bazig_hello", .{ .target = target, .optimize = optimize }).module("bazig_hello");
hello.addImport("bazig", bazig);
```

If the package imported its own copy, the build would work only while the application built Bazig with identical options. With `-Dsqlite=system` it failed with `file exists in modules 'bazig' and 'bazig0'`. The package keeps a lazy path or URL dependency on the framework for its own tests only.

## The install function

The root file exposes `install`, called before `finalize`:

```zig compile
const std = @import("std");
const bazig = @import("bazig");

pub const Options = struct {
    /// Routes live under this prefix, so applications choose where the module mounts.
    prefix: []const u8 = "/hello",
    greeting: []const u8 = "hello",
};

pub fn install(app: *bazig.Application, comptime options: Options) !void {
    const H = struct {
        fn show(ctx: *bazig.Context) anyerror!void {
            var buf: [64]u8 = undefined;
            try ctx.text(try std.fmt.bufPrint(&buf, options.greeting ++ ", {s}", .{ctx.param("name") orelse "?"}));
        }
    };
    const g = try app.group(options.prefix);
    try g.named(.GET, "/:name", "hello.show", H.show);
}

test "install mounts the route" {
    const t = std.testing;
    var app = try bazig.Application.init(t.allocator, .{});
    defer app.deinit();
    try install(&app, .{ .prefix = "/hi", .greeting = "salut" });
    app.finalize();
    var res = try bazig.testing.Client.init(&app, t.allocator, t.io).get("/hi/ada");
    defer res.deinit();
    try t.expectEqualStrings("salut, ada", res.body);
}
```

The application calls `try hello.install(&app, .{ .prefix = "/greet" });` next to its own routes.

## Rules

- **Mount under a caller-chosen prefix** and name routes `NAME.*`, so `app.url` works and names cannot collide with the application's.
- **Options are comptime.** Handlers are plain function pointers without a closure, and an application provides one service struct that a module cannot add to. A module that needs runtime state must be generic over the application's service type. A multi-service API is an after-1.0 question.
- **Own your allocations.** Document who frees what and how long slices stay valid.
- **Middleware is global.** `app.use` runs for every matched route, so a module that adds one says so, and keeps it cheap and side-effect free for routes it does not own.
- **Declare support.** State the Bazig minor versions the package supports, and rely only on the public API listed in [api-surface.txt](../api-surface.txt). See [API stability](api-stability.md).
- **Test with the framework's test client**, as above, not a socket.

## Not provided

No registry, no plugin loader, no migrations merged from packages. A module that needs tables ships its migration as a file or function the application copies or calls from its own migration list.
