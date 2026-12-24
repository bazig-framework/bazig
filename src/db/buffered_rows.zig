const std = @import("std");
const db = @import("root.zig");

/// Network drivers reuse one cell buffer. Each outstanding Rows owns its column
/// metadata until deinit, even after exhaustion or rollback ends its cursor.
pub fn BufferedRows(comptime State: type, comptime Column: type, comptime Cell: type) type {
    return struct {
        const Self = @This();
        const Handle = struct {
            owner: *State,
            node: std.DoublyLinkedList.Node = .{},
            columns: std.ArrayList(Column),
            names: std.ArrayList(u8),
            index: ?usize = null,
        };

        first: Handle = undefined,
        live: std.DoublyLinkedList = .{},
        active: ?*Handle = null,

        pub fn query(s: *State, sql: []const u8, params: []const db.Value, comptime run: anytype, vtable: *const db.Rows.VTable) db.Error!db.Rows {
            const set = &s.results;
            const h = if (set.live.first == null) &set.first else try s.gpa.create(Handle);
            errdefer if (h != &set.first) s.gpa.destroy(h);
            try run(s, sql, params, false);
            h.* = .{ .owner = s, .columns = s.columns, .names = s.col_names };
            s.columns = .empty;
            s.col_names = .empty;
            set.live.prepend(&h.node);
            if (s.row_count != 0) set.active = h;
            return .{ .ptr = h, .vtable = vtable };
        }

        fn handle(r: *const db.Rows) *Handle {
            return @ptrCast(@alignCast(r.ptr));
        }

        pub fn owner(r: *const db.Rows) *State {
            return handle(r).owner;
        }

        fn release(h: *Handle) void {
            const s = h.owner;
            const set = &s.results;
            if (set.active == h) set.active = null;
            set.live.remove(&h.node);
            // Keep one pair of buffers for the next query.
            if (s.columns.capacity == 0 and s.col_names.capacity == 0) {
                s.columns = h.columns;
                s.col_names = h.names;
            } else {
                h.columns.deinit(s.gpa);
                h.names.deinit(s.gpa);
            }
            if (h != &set.first) s.gpa.destroy(h);
        }

        pub fn reset(set: *Self) void {
            while (set.live.first) |node| release(@fieldParentPtr("node", node));
        }

        pub fn deinit(r: *db.Rows) void {
            release(handle(r));
        }

        pub fn next(r: *db.Rows) db.Error!bool {
            const h = handle(r);
            const s = h.owner;
            if (s.results.active != h) return false;
            const index = if (h.index) |i| i + 1 else 0;
            if (index >= s.row_count) {
                s.results.active = null;
                return false;
            }
            h.index = index;
            return true;
        }

        pub fn columnCount(r: *const db.Rows) usize {
            return handle(r).columns.items.len;
        }

        pub fn columnName(r: *const db.Rows, index: usize) db.Error![]const u8 {
            const h = handle(r);
            if (index >= h.columns.items.len) return error.ColumnRange;
            const col = h.columns.items[index];
            return h.names.items[col.name_start..][0..col.name_len];
        }

        pub fn currentCell(r: *const db.Rows, index: usize) db.Error!Cell {
            const h = handle(r);
            if (h.owner.results.active != h) return error.NoCurrentRow;
            const row = h.index orelse return error.NoCurrentRow;
            const count = h.columns.items.len;
            if (index >= count) return error.ColumnRange;
            return h.owner.cells.items[row * count + index];
        }
    };
}
