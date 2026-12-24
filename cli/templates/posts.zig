const bazig = @import("bazig");
const c = @import("../contracts.zig");

pub fn show(_: *bazig.Context, input: c.Show.Input) !c.Show.Response {
    return .{ .ok = input.params };
}

pub fn preview(_: *bazig.Context, input: c.Preview.Input) !c.Preview.Response {
    return .{ .ok = input.body };
}
