const b = @import("bazig");

pub const Post = struct {
    title: []const u8,
    pub const rules = .{ .title = .{ .required = true, .min = 3, .max = 160 } };
};
pub const PostId = struct { id: []const u8 };

pub const Show = b.Contract(.{
    .id = "showPost",
    .method = .GET,
    .path = "/api/posts/:id",
    .params = PostId,
    .responses = union(enum) { ok: PostId },
});
pub const Preview = b.Contract(.{
    .id = "previewPost",
    .method = .POST,
    .path = "/api/posts",
    .body = .{ .json = Post },
    .problems = .legacy,
    .responses = union(enum) { ok: Post },
});
pub const openapi = .{
    .info = .{ .title = "Posts", .version = "0.1.0" },
    .contracts = .{ Show, Preview },
};
