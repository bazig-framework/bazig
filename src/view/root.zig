//! Rendering borrows the model and writer for the duration of the call. No allocator or retained
//! state is required.
const std = @import("std");
const values = @import("values.zig");
pub const TrustedHtml = values.TrustedHtml;
pub const Head = values.Head;
pub const Alternate = values.Alternate;
pub const Image = values.Image;
pub const ImageVariant = values.ImageVariant;
pub const trusted = values.trusted;
pub const sanitize = values.sanitize;
pub const json = values.json;
pub const attribute = values.attribute;
pub const url = values.url;
pub const assetUrl = values.assetUrl;
pub const urlSegment = values.urlSegment;
pub const rootSegment = values.rootSegment;
pub const srcset = values.srcset;
pub const styleNumber = values.styleNumber;
pub const render = @import("http.zig").render;
pub const renderCompressed = @import("http.zig").renderCompressed;
pub const respond = @import("http.zig").respond;
pub const stream = @import("http.zig").stream;

fn Field(comptime T: type, comptime name: []const u8, comptime loc: []const u8) type {
    if (comptime std.mem.eql(u8, name, "len")) {
        switch (@typeInfo(T)) {
            .array => return usize,
            .pointer => |p| if (p.size == .slice or (p.size == .one and @typeInfo(p.child) == .array)) return usize,
            else => {},
        }
    }
    switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .one) return Field(p.child, name, loc),
        .@"struct" => if (@hasField(T, name)) return @FieldType(T, name),
        else => {},
    }
    @compileError(loc ++ ": unknown field '" ++ name ++ "' on " ++ @typeName(T));
}

/// Resolve a field at compile time, retaining the original template location.
pub inline fn field(value: anytype, comptime name: []const u8, comptime loc: []const u8) Field(@TypeOf(value), name, loc) {
    if (comptime std.mem.eql(u8, name, "len")) {
        switch (@typeInfo(@TypeOf(value))) {
            .array => return value.len,
            .pointer => |p| if (p.size == .slice or (p.size == .one and @typeInfo(p.child) == .array)) return value.len,
            else => {},
        }
    }
    return @field(value, name);
}

pub inline fn condition(value: anytype, comptime loc: []const u8) bool {
    if (@TypeOf(value) != bool) @compileError(loc ++ ": expected bool for @if");
    return value;
}

pub inline fn optional(value: anytype, comptime loc: []const u8) @TypeOf(value) {
    if (@typeInfo(@TypeOf(value)) != .optional) @compileError(loc ++ ": expected optional for @if capture");
    return value;
}

pub inline fn iterable(value: anytype, comptime loc: []const u8) @TypeOf(value) {
    switch (@typeInfo(@TypeOf(value))) {
        .array => return value,
        .pointer => |p| if (p.size == .slice or (p.size == .one and @typeInfo(p.child) == .array)) return value,
        else => {},
    }
    @compileError(loc ++ ": expected slice or array for @for");
}

fn Component(comptime Page: type, comptime Props: type) type {
    return struct {
        pub const template = Page;
        props: Props,
    };
}

/// Any referenced model data must outlive the outer render call.
pub fn component(comptime Page: type, props: anytype) Component(Page, @TypeOf(props)) {
    return .{ .props = props };
}

pub fn write(out: *std.Io.Writer, value: anytype, comptime loc: []const u8) !void {
    const T = @TypeOf(value);
    if (T == Head or T == Image) return value.render(out);
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "template") and @hasField(T, "props") and
        T == Component(T.template, @FieldType(T, "props")))
    {
        return T.template.renderFrom(out, value.props, "\nincluded from " ++ loc);
    }
    return values.write(out, value, loc);
}
