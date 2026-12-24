const b = @import("bazig");

pub const Task = struct {
    id: u32,
    title: []const u8,
    details: []const u8,
    done: bool,
};

pub const NewTask = struct {
    title: []const u8,
    details: []const u8 = "",

    pub const rules = .{
        .title = .{ .required = true, .min = 3, .max = 80 },
        .details = .{ .max = 280 },
    };
    pub const schema = .{
        .title = .{ .description = "Short task title (3-80 UTF-8 bytes)" },
        .details = .{ .description = "Optional task notes (up to 280 UTF-8 bytes)" },
    };
};

pub const TaskList = struct {
    items: []const Task,
};

pub const AppInfo = struct {
    name: []const u8,
    version: []const u8,
    locales: []const []const u8,
    default_locale: []const u8,
};

pub const get_info = b.Contract(.{
    .id = "getInfo",
    .method = .GET,
    .path = "/api/info",
    .summary = "Application metadata and available locales",
    .tags = &.{"app"},
    .responses = union(enum) {
        ok: AppInfo,
    },
});

pub const list_tasks = b.Contract(.{
    .id = "listTasks",
    .method = .GET,
    .path = "/api/tasks",
    .summary = "List tasks",
    .tags = &.{"tasks"},
    .responses = union(enum) {
        ok: TaskList,
    },
});

pub const create_task = b.Contract(.{
    .id = "createTask",
    .method = .POST,
    .path = "/api/tasks",
    .summary = "Create a task",
    .tags = &.{"tasks"},
    .body = .{ .json = NewTask },
    .responses = union(enum) {
        created: Task,
    },
});

pub const toggle_task = b.Contract(.{
    .id = "toggleTask",
    .method = .PATCH,
    .path = "/api/tasks/:id",
    .summary = "Toggle task completion",
    .tags = &.{"tasks"},
    .params = struct { id: u32 },
    .responses = union(enum) {
        ok: Task,
        not_found: b.contract.ProblemDetails,
    },
});

pub const delete_task = b.Contract(.{
    .id = "deleteTask",
    .method = .DELETE,
    .path = "/api/tasks/:id",
    .summary = "Delete a task",
    .tags = &.{"tasks"},
    .params = struct { id: u32 },
    .responses = union(enum) {
        no_content,
        not_found: b.contract.ProblemDetails,
    },
});

pub const openapi = .{
    .info = .{ .title = "Bazig Vue SPA API", .version = "0.1.0" },
    .contracts = .{ get_info, list_tasks, create_task, toggle_task, delete_task },
};
