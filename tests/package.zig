const std = @import("std");
const bazig = @import("bazig");

test "consumers can read the package version as semantic versioning" {
    _ = try std.SemanticVersion.parse(bazig.version);
}

test {
    _ = @import("application.zig");
    _ = @import("http.zig");
    _ = @import("network.zig");
    _ = @import("developer.zig");
    _ = @import("web.zig");
    _ = @import("replies.zig");
    _ = @import("html.zig");
    _ = @import("upload.zig");
    _ = @import("sse.zig");
    _ = @import("websocket.zig");
    _ = @import("tls.zig");
}
