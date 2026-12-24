pub const Flash = struct {
    success: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    info: ?[]const u8 = null,
};

pub const User = struct {
    id: i64,
    username: []const u8,
    email: []const u8,
    verified: bool,
};

pub const SharedProps = struct {
    app_name: []const u8,
    locale: []const u8,
    dir: []const u8,
    locales: []const []const u8,
    flash: Flash,
    csrf: []const u8,
    user: ?User,
    unread: u32,
};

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

pub const ProjectsProps = struct {
    projects: []const Project,
    can_create: bool,
};

pub const AccountProps = struct {
    mode: []const u8,
    @"error": ?[]const u8 = null,
    notice: ?[]const u8 = null,
    username: []const u8 = "",
    email: []const u8 = "",
};

pub const InboxItem = struct {
    id: i64,
    kind: []const u8,
    data: []const u8,
    read: bool,
    created_ms: i64,
};

pub const InboxProps = struct {
    items: []const InboxItem,
    unread: u32,
};

pub const typescript = .{ SharedProps, ProjectsProps, AccountProps, InboxProps };
