const b = @import("bazig");
const ProblemDetails = b.contract.ProblemDetails;
const PhotoFields = struct { caption: []const u8 = "" };

const Role = enum { admin, member, owner };
const Author = struct { id: u64, name: ?[]const u8, role: Role = .member };
const Access = enum { admin };
const Post = struct { id: u32, title: []const u8, author: Author, score: f64 };
const NewPost = struct { title: []const u8, slug: []const u8, body: []const u8 = "", rating: []const u8 = "3" };
pub const create_post = b.Contract(.{
    .id = "createPost",
    .method = .POST,
    .path = "/blogs/:blog/posts",
    .params = struct { blog: u32 },
    .body = .{ .json = NewPost },
    .responses = union(enum) { created: Post, not_found: ProblemDetails },
});
pub const list_posts = b.Contract(.{
    .id = "listPosts",
    .method = .GET,
    .path = "/blogs/:blog/posts",
    .params = struct { blog: u32 },
    .query = struct { page: u32, role: ?Access = null, limit: u8 },
    .responses = union(enum) { ok: []const struct { u32 } },
});
const Status = union(enum) { ready: []const u8, failed: []const u8 };
const Photo = struct { id: u32, status: Status, position: struct { f32, f32 } };
pub const upload_photo = b.Contract(.{
    .id = "uploadPhoto",
    .method = .POST,
    .path = "/photos",
    .body = .{ .json = PhotoFields },
    .responses = union(enum) { created: Photo, unprocessable_entity: ProblemDetails },
});
