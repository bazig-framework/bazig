const std = @import("std");
const b = @import("bazig");
const openapi = @import("bazig_openapi");
const ProblemDetails = b.contract.ProblemDetails;

const Role = enum { admin, member };
const Author = struct { id: u64, name: []const u8, role: Role = .member };
const Post = struct {
    id: u32,
    title: []const u8,
    author: Author,
    tags: []const []const u8,
    score: ?f64,

    pub const schema = .{ .score = .{ .description = "Average rating", .deprecated = true } };
};
const NewPost = struct {
    title: []const u8,
    body: []const u8 = "",
    rating: u8 = 3,
    published: ?[]const u8 = null,

    pub const rules = .{ .title = .{ .required = true, .min = 2, .max = 80 }, .rating = .{ .min = 1, .max = 5 } };
    pub const schema = .{
        .title = .{ .description = "Shown in lists", .example = "\"Hello\"" },
        .published = .{ .override = "{\"type\": \"string\", \"format\": \"date-time\"}" },
    };
};
const Status = union(enum) { pending, ready: []const u8 };
const Photo = struct { id: u32, status: Status, position: struct { f32, f32 } };
const PhotoFields = struct { caption: []const u8 = "" };
const Login = struct { email: []const u8, remember: bool = false };

const create_post = b.Contract(.{
    .id = "createPost",
    .method = .POST,
    .path = "/blogs/:blog/posts",
    .summary = "Create a post",
    .tags = &.{"posts"},
    .security = &.{.{ .name = "session", .scheme = .{ .session = "sid" } }},
    .params = struct { blog: u32 },
    .query = struct { draft: bool = false },
    .headers = struct { @"x-trace": ?[]const u8 = null },
    .body = .{ .json = NewPost },
    .responses = union(enum) { created: Post, not_found: ProblemDetails },
});
const list_posts = b.Contract(.{
    .id = "listPosts",
    .method = .GET,
    .path = "/blogs/:blog/posts",
    .tags = &.{"posts"},
    .params = struct { blog: u32 },
    .query = struct {
        page: u32 = 1,
        role: ?Role = null,

        pub const rules = .{ .page = .{ .min = 1 } };
        pub const schema = .{ .page = .{ .description = "Starts at 1" } };
    },
    .responses = union(enum) { ok: []const Post },
});
const export_posts = b.Contract(.{
    .id = "exportPosts",
    .method = .GET,
    .path = "/exports/posts.csv",
    .description = "All posts as CSV.",
    .deprecated = true,
    .security = &.{
        .{ .name = "token", .scheme = .{ .bearer = "JWT" }, .scopes = &.{"posts:read"} },
        .{ .name = "key", .scheme = .{ .api_key = .{ .in = .header, .name = "X-Api-Key" } } },
    },
    .responses = union(enum) { ok: b.contract.Binary("text/csv") },
});
const delete_post = b.Contract(.{
    .id = "deletePost",
    .method = .DELETE,
    .path = "/posts/:id",
    .security = &.{.{ .name = "session", .scheme = .{ .session = "sid" } }},
    .params = struct { id: u64 },
    .cookies = struct { csrf: []const u8 },
    .responses = union(enum) { no_content: void, forbidden: ProblemDetails },
    .problems = .legacy,
});
const upload_photo = b.Contract(.{
    .id = "uploadPhoto",
    .method = .POST,
    .path = "/photos",
    .body = .{ .multipart = PhotoFields },
    .responses = union(enum) { created: Photo, unprocessable_entity: ProblemDetails },
});
const sign_in = b.Contract(.{
    .id = "signIn",
    .method = .POST,
    .path = "/session",
    .security = &.{.{ .name = "signature", .scheme = .{ .custom = "HMAC of the body in X-Signature" } }},
    .body = .{ .form = Login },
    .responses = union(enum) { see_other: void },
});

const info: openapi.Info = .{
    .title = "Blog",
    .version = "1.0.0",
    .description = "Example API",
    .servers = &.{"https://api.example.com"},
};

fn render(gpa: std.mem.Allocator, comptime contracts: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try openapi.write(gpa, &out.writer, info, contracts);
    return out.toOwnedSlice();
}

test "exports a deterministic OpenAPI 3.1 document" {
    const gpa = std.testing.allocator;
    const doc = try render(gpa, .{ create_post, list_posts, export_posts, delete_post, upload_photo, sign_in });
    defer gpa.free(doc);
    try std.testing.expectEqualStrings(@embedFile("openapi/blog.json"), doc);

    const shuffled = try render(gpa, .{ sign_in, upload_photo, delete_post, export_posts, list_posts, create_post });
    defer gpa.free(shuffled);
    try std.testing.expectEqualStrings(doc, shuffled);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, doc, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("3.1.1", parsed.value.object.get("openapi").?.string);
}

fn renderClient(gpa: std.mem.Allocator, comptime contracts: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try openapi.writeClient(&out.writer, contracts);
    return out.toOwnedSlice();
}

test "generates a deterministic typed Fetch client" {
    const gpa = std.testing.allocator;
    const client = try renderClient(gpa, .{ create_post, list_posts, export_posts, delete_post, upload_photo, sign_in });
    defer gpa.free(client);
    try std.testing.expectEqualStrings(@embedFile("openapi/blog.client.ts"), client);

    const shuffled = try renderClient(gpa, .{ sign_in, upload_photo, delete_post, export_posts, list_posts, create_post });
    defer gpa.free(shuffled);
    try std.testing.expectEqualStrings(client, shuffled);

    var small: [64]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&small);
    try std.testing.expectError(error.WriteFailed, openapi.writeClient(&fixed, .{create_post}));
}

const v2 = @import("openapi/v2.zig");

fn compare(gpa: std.mem.Allocator, comptime old: anytype, comptime new: anytype) !struct { usize, []u8 } {
    const before = try render(gpa, old);
    defer gpa.free(before);
    const after = try render(gpa, new);
    defer gpa.free(after);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var report: std.Io.Writer.Allocating = .init(gpa);
    defer report.deinit();
    const count = try openapi.diff(arena.allocator(), before, after, &report.writer);
    return .{ count, try report.toOwnedSlice() };
}

test "diff accepts compatible changes" {
    const gpa = std.testing.allocator;
    const count, const report = try compare(gpa, .{ create_post, list_posts }, .{ export_posts, list_posts, create_post });
    defer gpa.free(report);
    try std.testing.expectEqualStrings("", report);
    try std.testing.expectEqual(0, count);
}

test "diff reports breaking changes" {
    const gpa = std.testing.allocator;
    const count, const report = try compare(
        gpa,
        .{ create_post, list_posts, delete_post, upload_photo, sign_in },
        .{ v2.create_post, v2.list_posts, v2.upload_photo, sign_in },
    );
    defer gpa.free(report);
    try std.testing.expectEqualStrings(
        \\- GET /blogs/{blog}/posts: query parameter `page` is now required
        \\- GET /blogs/{blog}/posts: query parameter `role` no longer accepts `member`
        \\- GET /blogs/{blog}/posts: new required query parameter `limit`
        \\- GET /blogs/{blog}/posts: 200 response field `[]` changed from object to array
        \\- POST /blogs/{blog}/posts: request body field `rating` changed from integer to string
        \\- POST /blogs/{blog}/posts: request body field `published` was removed
        \\- POST /blogs/{blog}/posts: request body field `slug` is newly required
        \\- POST /blogs/{blog}/posts: 201 response field `author.name` may now be null
        \\- POST /blogs/{blog}/posts: 201 response field `author.role` may now be `owner`
        \\- POST /blogs/{blog}/posts: removed 201 response field `tags`
        \\- POST /photos: request body is no longer multipart/form-data
        \\- POST /photos: 201 response field `status` may now be variant `failed`
        \\- removed endpoint DELETE /posts/{id}
        \\
    , report);
    try std.testing.expectEqual(13, count);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.InvalidDocument, openapi.diff(arena.allocator(), "{\"openapi\": \"3.1.1\"}", "{\"paths\": {}}", &sink.writer));
    try std.testing.expectError(error.InvalidDocument, openapi.diff(arena.allocator(), "[", "{\"paths\": {}}", &sink.writer));
}

test "rejects annotations that are not JSON" {
    const Bad = struct {
        name: []const u8,
        pub const schema = .{ .name = .{ .example = "Ada" } };
    };
    const bad = b.Contract(.{
        .id = "bad",
        .method = .POST,
        .path = "/bad",
        .body = .{ .json = Bad },
        .responses = union(enum) { no_content: void },
    });
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(error.InvalidJson, openapi.write(std.testing.allocator, &out.writer, info, .{bad}));
}

test "reports allocation failures" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var buf: [1 << 16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.OutOfMemory, openapi.write(failing.allocator(), &out, info, .{create_post}));
}

test "serves the document only where exposure allows" {
    const t = std.testing;
    const contracts = .{ create_post, list_posts };
    const expected = try render(t.allocator, contracts);
    defer t.allocator.free(expected);

    var production = try b.Application.init(t.allocator, .{});
    defer production.deinit();
    try t.expect(!try openapi.serve(&production, info, contracts, .{}));
    try t.expect(try openapi.serve(&production, info, contracts, .{ .path = "/api/spec.json", .expose = .always }));
    production.finalize();
    const client = b.testing.Client.init(&production, t.allocator, t.io);
    var missing = try client.get("/openapi.json");
    defer missing.deinit();
    try missing.expectStatus(.not_found);
    var exposed = try client.get("/api/spec.json");
    defer exposed.deinit();
    try exposed.expectStatus(.ok);
    try t.expectEqualStrings("application/json", exposed.header("content-type").?);
    try exposed.expectBody(expected);

    var development = try b.Application.init(t.allocator, .{ .development = true });
    defer development.deinit();
    try t.expect(try openapi.serve(&development, info, contracts, .{}));
    development.finalize();
    var served = try b.testing.Client.init(&development, t.allocator, t.io).get("/openapi.json");
    defer served.deinit();
    try served.expectBody(expected);
}
