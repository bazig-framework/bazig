const bazig = @import("bazig");
const ProblemDetails = bazig.contract.ProblemDetails;

pub const Article = struct {
    id: i64,
    title: []const u8,
    published: bool,
    assets: i64,
    processed: i64,
};

pub const NewArticle = struct {
    title: []const u8,

    pub const rules = .{ .title = .{ .required = true, .min = 3, .max = 200 } };
    pub const schema = .{
        .title = .{ .description = "Article title (3-200 UTF-8 bytes)", .example = "\"Background services\"" },
    };
};

pub const AssetUpload = struct {
    caption: []const u8 = "",

    pub const rules = .{ .caption = .{ .max = 120 } };
    pub const schema = .{
        .caption = .{ .description = "Optional caption stored with the uploaded asset" },
    };
};

pub const AssetAccepted = struct {
    asset: i64,
};

pub const Published = struct {
    published: i64,
};

const bearer: []const bazig.contract.Security = &.{
    .{ .name = "adminToken", .scheme = .{ .bearer = "Admin token" } },
};

pub const get_article = bazig.Contract(.{
    .id = "getArticle",
    .method = .GET,
    .path = "/articles/:id",
    .summary = "Read an article summary",
    .tags = &.{"articles"},
    .params = struct { id: i64 },
    .responses = union(enum) {
        ok: Article,
        not_found: ProblemDetails,
    },
});

pub const create_article = bazig.Contract(.{
    .id = "createArticle",
    .method = .POST,
    .path = "/articles",
    .summary = "Create a draft article",
    .tags = &.{"articles"},
    .security = bearer,
    .body = .{ .json = NewArticle },
    .responses = union(enum) {
        created: Article,
        unauthorized: ProblemDetails,
    },
});

pub const upload_asset = bazig.Contract(.{
    .id = "uploadAsset",
    .method = .POST,
    .path = "/articles/:id/assets",
    .summary = "Upload an article asset for background processing",
    .tags = &.{"assets"},
    .security = bearer,
    .params = struct { id: i64 },
    .body = .{ .multipart = AssetUpload },
    .responses = union(enum) {
        accepted: AssetAccepted,
        unauthorized: ProblemDetails,
        not_found: ProblemDetails,
        unprocessable_entity: ProblemDetails,
    },
});

pub const publish_article = bazig.Contract(.{
    .id = "publishArticle",
    .method = .POST,
    .path = "/articles/:id/publish",
    .summary = "Publish an article and queue subscriber notifications",
    .tags = &.{"articles"},
    .security = bearer,
    .params = struct { id: i64 },
    .responses = union(enum) {
        accepted: Published,
        unauthorized: ProblemDetails,
        not_found: ProblemDetails,
    },
});

pub const openapi = .{
    .info = .{ .title = "Bazig services example", .version = "0.5.0" },
    .contracts = .{ get_article, create_article, upload_asset, publish_article },
};
