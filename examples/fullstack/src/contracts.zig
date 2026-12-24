const bazig = @import("bazig");
const ProblemDetails = bazig.contract.ProblemDetails;

pub const Project = struct {
    id: i64,
    owner_id: i64,
    owner: []const u8,
    title: []const u8,
    summary: []const u8,
    status: []const u8,
    published: bool,
    can_edit: bool,
    created_at: i64,
    updated_at: i64,
};

pub const ProjectInput = struct {
    title: []const u8,
    summary: []const u8 = "",

    pub const rules = .{
        .title = .{ .required = true, .min = 3, .max = 120 },
        .summary = .{ .max = 500 },
    };
    pub const schema = .{
        .title = .{ .description = "Project title (3-120 UTF-8 bytes)", .example = "\"Browser project\"" },
        .summary = .{ .description = "Optional short summary (up to 500 UTF-8 bytes)" },
    };
};

pub const ProjectList = struct {
    items: []const Project,
};

const session: []const bazig.contract.Security = &.{
    .{ .name = "session", .scheme = .{ .session = "bazig_session" } },
};

pub const list_projects = bazig.Contract(.{
    .id = "listProjects",
    .method = .GET,
    .path = "/api/projects",
    .summary = "List published projects and the signed-in user's drafts",
    .tags = &.{"projects"},
    .responses = union(enum) { ok: ProjectList },
});

pub const get_project = bazig.Contract(.{
    .id = "getProject",
    .method = .GET,
    .path = "/api/projects/:id",
    .summary = "Read a project visible to the viewer",
    .tags = &.{"projects"},
    .params = struct { id: i64 },
    .responses = union(enum) {
        ok: Project,
        not_found: ProblemDetails,
    },
});

pub const create_project = bazig.Contract(.{
    .id = "createProject",
    .method = .POST,
    .path = "/api/projects",
    .summary = "Create a draft project",
    .tags = &.{"projects"},
    .security = session,
    .body = .{ .json = ProjectInput },
    .responses = union(enum) {
        created: Project,
        unauthorized: ProblemDetails,
        forbidden: ProblemDetails,
    },
});

pub const update_project = bazig.Contract(.{
    .id = "updateProject",
    .method = .PUT,
    .path = "/api/projects/:id",
    .summary = "Update a project owned by the signed-in user",
    .tags = &.{"projects"},
    .security = session,
    .params = struct { id: i64 },
    .body = .{ .json = ProjectInput },
    .responses = union(enum) {
        ok: Project,
        unauthorized: ProblemDetails,
        forbidden: ProblemDetails,
        not_found: ProblemDetails,
    },
});

pub const delete_project = bazig.Contract(.{
    .id = "deleteProject",
    .method = .DELETE,
    .path = "/api/projects/:id",
    .summary = "Delete a project owned by the signed-in user",
    .tags = &.{"projects"},
    .security = session,
    .params = struct { id: i64 },
    .responses = union(enum) {
        no_content: void,
        unauthorized: ProblemDetails,
        forbidden: ProblemDetails,
        not_found: ProblemDetails,
    },
});

pub const publish_project = bazig.Contract(.{
    .id = "publishProject",
    .method = .POST,
    .path = "/api/projects/:id/publish",
    .summary = "Publish a project and notify verified users",
    .tags = &.{"projects"},
    .security = session,
    .params = struct { id: i64 },
    .responses = union(enum) {
        ok: Project,
        unauthorized: ProblemDetails,
        forbidden: ProblemDetails,
        not_found: ProblemDetails,
    },
});

pub const unpublish_project = bazig.Contract(.{
    .id = "unpublishProject",
    .method = .POST,
    .path = "/api/projects/:id/unpublish",
    .summary = "Return a published project to draft",
    .tags = &.{"projects"},
    .security = session,
    .params = struct { id: i64 },
    .responses = union(enum) {
        ok: Project,
        unauthorized: ProblemDetails,
        forbidden: ProblemDetails,
        not_found: ProblemDetails,
    },
});

pub const openapi = .{
    .info = .{ .title = "Bazig fullstack example", .version = "0.5.0" },
    .contracts = .{ list_projects, get_project, create_project, update_project, delete_project, publish_project, unpublish_project },
};
