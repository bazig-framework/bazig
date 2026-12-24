pub const Event = struct { record_id: i64 };

pub const Sample = struct {
    pub fn handle(_: *Sample, event: Event) !void {
        _ = event;
    }
};
