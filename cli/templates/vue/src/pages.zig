pub const Flash = struct {
    success: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    info: ?[]const u8 = null,
};

pub const SharedProps = struct {
    app_name: []const u8,
    locale: []const u8,
    dir: []const u8,
    locales: []const []const u8,
    flash: Flash,
};

pub const Task = struct {
    id: u32,
    title: []const u8,
    details: []const u8,
    done: bool,
};

pub const HomeProps = struct {
    version: []const u8,
    task_count: u32,
};

pub const TasksProps = struct {
    tasks: []const Task,
    open_count: u32,
    reload_seq: u32,
};

pub const SettingsProps = struct {
    default_locale: []const u8,
    asset_version: []const u8,
};

pub const typescript = .{ SharedProps, HomeProps, TasksProps, SettingsProps };
