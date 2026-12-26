/// The bytes have static lifetime.
pub const version: []const u8 = @import("build_options").version;
/// True when built with `-Dtls=openssl` on Linux.
pub const tls_enabled: bool = @import("build_options").tls_openssl;

pub const Config = @import("config.zig");
pub const Application = @import("application.zig");

pub const Workspace = @import("workspace.zig");

pub const Context = @import("context.zig");
pub const Handler = @import("routing.zig").Handler;

pub const serveConnection = @import("http.zig").serveConnection;

pub const Server = @import("server.zig");

pub const sse = @import("sse.zig");

pub const websocket = @import("websocket.zig");

pub const metrics = @import("metrics.zig");

pub const keys = @import("keys.zig");

pub const testing = @import("testing.zig");

pub const RequestLog = Config.RequestLog;

pub const forms = @import("forms.zig");
pub const Form = forms.Form;
pub const FormResult = forms.FormResult;
pub const Problem = @import("validation.zig").Problem;
pub const validation = @import("validation.zig");

pub const contract = @import("contract.zig");
pub const Contract = contract.Contract;

/// Escape text for HTML content or quoted attributes: `print("<p>{f}</p>", .{bazig.escape(s)})`.
pub const escape = @import("forms.zig").escape;

pub const html = @import("html.zig");

pub const shutdown = @import("shutdown.zig");

pub const multipart = @import("multipart.zig");
pub const Upload = multipart.Upload;
pub const compress = @import("compress.zig");
