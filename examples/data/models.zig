const std = @import("std");
const db = @import("bazig_db");

pub const Author = struct {
    id: i64 = 0,
    name: []const u8,
    pub const table = "authors";
};

pub const Tag = struct {
    id: i64 = 0,
    name: []const u8,
    pub const table = "tags";
};

pub const Post = struct {
    id: i64 = 0,
    author_id: i64,
    slug: []const u8,
    title: []const u8,
    published: bool = false,

    pub const table = "posts";
    pub const relations = .{
        .author = db.belongsTo(Author, .author_id),
        .tags = db.manyToMany(Tag, "post_tags", "post_id", "tag_id"),
    };
};

fn defaultAuthor(alloc: std.mem.Allocator, seq: u64) std.mem.Allocator.Error!Author {
    return .{ .name = try std.fmt.allocPrint(alloc, "Author {d}", .{seq}) };
}

fn defaultPost(alloc: std.mem.Allocator, seq: u64) std.mem.Allocator.Error!Post {
    const slug = try std.fmt.allocPrint(alloc, "post-{d}", .{seq});
    errdefer alloc.free(slug);
    const title = try std.fmt.allocPrint(alloc, "Post #{d}", .{seq});
    return .{ .author_id = 1, .slug = slug, .title = title, .published = true };
}

pub const AuthorFactory = db.Factory(Author, defaultAuthor);
pub const PostFactory = db.Factory(Post, defaultPost);
