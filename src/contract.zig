//! Decoded strings live in request storage or borrow the request, and are valid until the request
//! ends.
const std = @import("std");
const builtin = @import("builtin");
const Context = @import("context.zig");
const validation = @import("validation.zig");
const forms = @import("forms.zig");
const multipart = @import("multipart.zig");

pub const Location = enum { path, query, header, cookie, body };

pub const Body = union(enum) {
    none,
    json: type,
    form: type,
    multipart: type,
};

pub const Problems = enum { rfc9457, legacy };

/// A violation returns `error.ContractViolation` before anything is sent.
pub const Check = enum { debug, always, never };

/// Enforcement stays explicit in handlers or middleware.
pub const Security = struct {
    name: []const u8,
    scheme: Scheme,
    scopes: []const []const u8 = &.{},

    pub const Scheme = union(enum) {
        session: []const u8,
        bearer: []const u8,
        api_key: struct { in: enum { header, query, cookie }, name: []const u8 },
        custom: []const u8,
    };
};

pub const Annotation = struct {
    description: []const u8 = "",
    format: []const u8 = "",
    example: ?[]const u8 = null,
    deprecated: bool = false,
    override: ?[]const u8 = null,
};

pub const Spec = struct {
    id: []const u8,
    method: std.http.Method,
    path: []const u8,
    summary: []const u8 = "",
    description: []const u8 = "",
    tags: []const []const u8 = &.{},
    deprecated: bool = false,
    security: []const Security = &.{},
    params: type = struct {},
    query: type = struct {},
    headers: type = struct {},
    cookies: type = struct {},
    body: Body = .none,
    responses: type,
    problems: Problems = .rfc9457,
    check: Check = .debug,
};

pub fn Binary(comptime media: []const u8) type {
    comptime for (media) |c| if (c <= 32 or c >= 127) @compileError("invalid media type: " ++ media);
    return struct {
        pub const media_type = media;
        /// Borrowed until the response is sent.
        bytes: []const u8,
    };
}

pub const FieldError = struct {
    in: Location,
    field: []const u8,
    code: []const u8,
    limits: validation.Limits = .{},
    message: ?[]const u8 = null,

    pub fn jsonStringify(e: FieldError, w: anytype) !void {
        try w.beginObject();
        try w.objectField("in");
        try w.write(@tagName(e.in));
        try w.objectField("field");
        try w.write(e.field);
        try w.objectField("code");
        try w.write(e.code);
        if (e.limits.min != null or e.limits.max != null) {
            try w.objectField("params");
            try w.write(e.limits);
        }
        if (e.message) |m| {
            try w.objectField("message");
            try w.write(m);
        }
        try w.endObject();
    }
};

pub const ProblemDetails = struct {
    type: []const u8 = "about:blank",
    title: []const u8 = "",
    detail: ?[]const u8 = null,
    instance: ?[]const u8 = null,
    code: ?[]const u8 = null,
    errors: []const FieldError = &.{},
};

/// The message must live until the request ends.
pub const Describe = *const fn (*Context, FieldError) anyerror!?[]const u8;

/// `file` and `files` live until the response is sent unless kept.
pub fn Multipart(comptime T: type) type {
    return struct { fields: T, file: ?*multipart.File, files: []multipart.File = &.{} };
}

pub fn Contract(comptime spec: Spec) type {
    comptime verify(spec);
    return struct {
        pub const definition = spec;
        pub const Input = struct {
            params: spec.params,
            query: spec.query,
            headers: spec.headers,
            cookies: spec.cookies,
            body: switch (spec.body) {
                .none => void,
                .json, .form => |T| T,
                .multipart => |T| Multipart(T),
            },
        };
        pub const Response = spec.responses;
    };
}

fn verify(comptime spec: Spec) void {
    @setEvalBranchQuota(20_000);
    const id = spec.id;
    if (id.len == 0 or !(std.ascii.isAlphabetic(id[0]) or id[0] == '_')) @compileError("invalid operation id: \"" ++ id ++ "\"");
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') @compileError("invalid operation id: \"" ++ id ++ "\"");
    if (spec.path.len == 0 or spec.path[0] != '/') @compileError(id ++ ": path must start with '/'");

    const params = @typeInfo(spec.params).@"struct";
    var captures = 0;
    var parts = std.mem.splitScalar(u8, spec.path, '/');
    while (parts.next()) |part| if (part.len > 1 and part[0] == ':') {
        if (!@hasField(spec.params, part[1..])) @compileError(id ++ ": path capture `" ++ part ++ "` has no field in params");
        captures += 1;
    };
    if (captures != params.field_names.len) @compileError(id ++ ": every params field must be a capture in " ++ spec.path);
    for (params.field_types) |F| if (@typeInfo(F) == .optional) @compileError(id ++ ": path parameters cannot be optional");

    if (spec.body != .none and (spec.method == .GET or spec.method == .HEAD))
        @compileError(id ++ ": " ++ @tagName(spec.method) ++ " operations cannot declare a body");
    switch (spec.body) {
        .none => {},
        inline else => |T| if (@typeInfo(T) != .@"struct") @compileError(id ++ ": body must be a struct, found " ++ @typeName(T)),
    }

    const info = switch (@typeInfo(spec.responses)) {
        .@"union" => |u| u,
        else => @compileError(id ++ ": responses must be a union(enum)"),
    };
    if (info.tag_type == null) @compileError(id ++ ": responses must be a union(enum)");
    if (info.field_names.len == 0) @compileError(id ++ ": declare at least one response");
    for (info.field_names) |name| {
        if (!@hasField(std.http.Status, name)) @compileError(id ++ ": response `" ++ name ++ "` is not a std.http.Status name");
        const code = @backingInt(@field(std.http.Status, name));
        if (code < 200 or code > 599) @compileError(id ++ ": response `" ++ name ++ "` must have a 2xx-5xx status");
    }

    var seen: []const type = &.{};
    for (.{ spec.params, spec.query, spec.headers, spec.cookies, spec.responses }) |T| seen = annotations(T, seen);
    switch (spec.body) {
        .none => {},
        inline else => |T| seen = annotations(T, seen),
    }
}

fn annotations(comptime T: type, comptime seen: []const type) []const type {
    for (seen) |S| if (S == T) return seen;
    var next: []const type = seen ++ &[_]type{T};
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (@hasDecl(T, "schema")) for (@typeInfo(@TypeOf(T.schema)).@"struct".field_names) |key| {
                if (!@hasField(T, key)) @compileError(@typeName(T) ++ ".schema names unknown field `" ++ key ++ "`");
                const given = @field(T.schema, key);
                var checked: Annotation = .{};
                for (@typeInfo(@TypeOf(given)).@"struct".field_names) |name| {
                    if (!@hasField(Annotation, name)) @compileError(@typeName(T) ++ ".schema." ++ key ++ " has unknown annotation `" ++ name ++ "`");
                    @field(checked, name) = @field(given, name);
                }
            };
            for (s.field_types) |F| next = annotations(F, next);
        },
        .@"union" => |u| for (u.field_types) |F| {
            next = annotations(F, next);
        },
        .optional => |o| next = annotations(o.child, next),
        .pointer => |p| next = annotations(p.child, next),
        .array => |a| next = annotations(a.child, next),
        else => {},
    }
    return next;
}

pub fn endpoint(comptime C: type, comptime handler: fn (*Context, C.Input) anyerror!C.Response) fn (*Context) anyerror!void {
    return struct {
        fn serve(ctx: *Context) anyerror!void {
            var input: C.Input = undefined;
            if (!try decode(C.definition, ctx, &input)) return;
            try respond(C.definition, ctx, try handler(ctx, input));
        }
    }.serve;
}

const Failure = union(enum) {
    invalid: FieldError,
    malformed: []const u8,
    unsupported: []const u8,
};

fn decode(comptime spec: Spec, ctx: *Context, input: anytype) !bool {
    const failure: Failure = fail: {
        if (try scalars(spec.params, ctx, .path, null, &input.params)) |e| break :fail .{ .invalid = e };
        const query: ?forms.Form = if (@typeInfo(spec.query).@"struct".field_names.len == 0) null else forms.parse(ctx.allocator(), ctx.query) catch |err| {
            if (err == error.OutOfMemory) return err;
            break :fail .{ .malformed = "invalid_query" };
        };
        if (try scalars(spec.query, ctx, .query, query, &input.query)) |e| break :fail .{ .invalid = e };
        if (try scalars(spec.headers, ctx, .header, null, &input.headers)) |e| break :fail .{ .invalid = e };
        if (try scalars(spec.cookies, ctx, .cookie, null, &input.cookies)) |e| break :fail .{ .invalid = e };
        switch (spec.body) {
            .none => input.body = {},
            .json => |T| switch (try validation.body(ctx, T)) {
                .valid => |value| input.body = value,
                .invalid => |p| break :fail .{ .invalid = .{ .in = .body, .field = p.field, .code = p.code, .limits = validation.limits(T, p.field) } },
                .unsupported => break :fail .{ .unsupported = "expected_json" },
                .malformed => break :fail .{ .malformed = "invalid_json" },
            },
            .form => |T| {
                var media = std.mem.splitScalar(u8, ctx.header("content-type") orelse "", ';');
                if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, media.first(), " \t"), "application/x-www-form-urlencoded"))
                    break :fail .{ .unsupported = "expected_form" };
                const form = forms.parse(ctx.allocator(), ctx.body) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    break :fail .{ .malformed = "invalid_form" };
                };
                switch (form.decode(T)) {
                    .valid => |value| input.body = value,
                    .invalid => |p| break :fail .{ .invalid = .{ .in = .body, .field = p.field, .code = p.code, .limits = validation.limits(T, p.field) } },
                }
            },
            .multipart => |T| {
                const upload = ctx.upload orelse break :fail .{ .unsupported = "expected_multipart" };
                switch (upload.form.decode(T)) {
                    .valid => |value| input.body = .{ .fields = value, .file = if (upload.file) |*file| file else null, .files = upload.files },
                    .invalid => |p| break :fail .{ .invalid = .{ .in = .body, .field = p.field, .code = p.code, .limits = validation.limits(T, p.field) } },
                }
            },
        }
        return true;
    };
    try reject(spec.problems, ctx, failure);
    return false;
}

fn reject(comptime problems: Problems, ctx: *Context, failure: Failure) !void {
    switch (problems) {
        .legacy => switch (failure) {
            .invalid => |e| {
                ctx.status = if (e.in == .path) .not_found else .unprocessable_entity;
                try ctx.json(validation.Problem{ .field = e.field, .code = e.code });
            },
            .malformed => |code| {
                ctx.status = .bad_request;
                try ctx.json(.{ .code = code });
            },
            .unsupported => |code| {
                ctx.status = .unsupported_media_type;
                try ctx.json(.{ .code = code });
            },
        },
        .rfc9457 => switch (failure) {
            .invalid => |e| {
                var item = e;
                if (ctx.describe) |describe| item.message = try describe(ctx, item);
                try problem(ctx, if (e.in == .path) .not_found else .unprocessable_entity, .{ .errors = &.{item} });
            },
            .malformed => |code| try problem(ctx, .bad_request, .{ .code = code }),
            .unsupported => |code| try problem(ctx, .unsupported_media_type, .{ .code = code }),
        },
    }
}

pub fn problem(ctx: *Context, status: std.http.Status, details: ProblemDetails) !void {
    var buf: [1024]u8 = undefined;
    var stream = try ctx.response.begin(status, "application/problem+json", &buf);
    var w: std.json.Stringify = .{ .writer = &stream.writer };
    try w.beginObject();
    try w.objectField("type");
    try w.write(details.type);
    try w.objectField("title");
    try w.write(if (details.title.len != 0) details.title else status.phrase() orelse "");
    try w.objectField("status");
    try w.write(@backingInt(status));
    inline for (.{ "detail", "instance", "code" }) |name| if (@field(details, name)) |value| {
        try w.objectField(name);
        try w.write(value);
    };
    if (details.errors.len != 0) {
        try w.objectField("errors");
        try w.write(details.errors);
    }
    try w.endObject();
    try stream.end();
}

fn scalars(comptime T: type, ctx: *Context, comptime in: Location, query: ?forms.Form, out: *T) !?FieldError {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        const Child = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
        const rule = validation.ruleFor(T, name);
        const dest = &@field(out, name);
        const raw: ?[]const u8 = switch (in) {
            .path => try pathValue(ctx, ctx.param(name).?) orelse return .{ .in = in, .field = name, .code = "type" },
            .query => query.?.get(name),
            .header => ctx.header(name),
            .cookie => ctx.cookie(name),
            .body => unreachable,
        };
        const present = if (raw) |text| Child == []const u8 or std.mem.trim(u8, text, " \t").len != 0 else false;
        if (present) {
            dest.* = scalar(Child, in, std.mem.trim(u8, raw.?, if (Child == []const u8) "" else " \t")) orelse
                return .{ .in = in, .field = name, .code = "type", .limits = validation.limits(T, name) };
        } else if (attrs.defaultValue(F)) |default| {
            dest.* = default;
        } else if (F != Child) {
            dest.* = null;
        } else return .{ .in = in, .field = name, .code = "required", .limits = validation.limits(T, name) };
        const value: ?Child = dest.*;
        if (value) |v| {
            if (validation.check(v, rule)) |code| return .{ .in = in, .field = name, .code = code, .limits = validation.limits(T, name) };
        } else if (validation.isRequired(rule)) return .{ .in = in, .field = name, .code = "required" };
    }
    return null;
}

fn scalar(comptime F: type, comptime in: Location, text: []const u8) ?F {
    return switch (@typeInfo(F)) {
        .int => std.fmt.parseInt(F, text, 10) catch null,
        .float => std.fmt.parseFloat(F, text) catch null,
        .bool => if (std.mem.eql(u8, text, "true")) true else if (std.mem.eql(u8, text, "false")) false else null,
        .@"enum" => std.meta.stringToEnum(F, text),
        else => if (F == []const u8) text else @compileError("unsupported " ++ @tagName(in) ++ " field type: " ++ @typeName(F)),
    };
}

fn pathValue(ctx: *Context, raw: []const u8) !?[]const u8 {
    const text = std.Uri.percentDecodeInPlace(try ctx.allocator().dupe(u8, raw));
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return null;
    return text;
}

fn respond(comptime spec: Spec, ctx: *Context, response: spec.responses) !void {
    switch (response) {
        inline else => |payload, tag| {
            const status = @field(std.http.Status, @tagName(tag));
            const P = @TypeOf(payload);
            if (comptime switch (spec.check) {
                .always => true,
                .never => false,
                .debug => builtin.mode == .debug,
            }) try conforms(P, payload);
            ctx.status = status;
            if (P == void) {
                try ctx.response.sendAs(status, "", "text/plain; charset=utf-8", null);
            } else if (P == ProblemDetails) {
                try problem(ctx, status, payload);
            } else if (@typeInfo(P) == .@"struct" and @hasDecl(P, "media_type") and P == Binary(P.media_type)) {
                try ctx.response.sendAs(status, payload.bytes, P.media_type, null);
            } else try ctx.json(payload);
        },
    }
}

fn conforms(comptime T: type, value: T) error{ContractViolation}!void {
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| {
            const field = @field(value, name);
            const unwrapped = if (@typeInfo(F) == .optional) field else @as(?F, field);
            if (unwrapped) |v| {
                if (validation.check(v, validation.ruleFor(T, name)) != null) return error.ContractViolation;
            } else if (validation.isRequired(validation.ruleFor(T, name))) return error.ContractViolation;
            try conforms(F, field);
        },
        .optional => |o| if (value) |v| try conforms(o.child, v),
        .pointer => |p| if (p.size == .slice and p.child != u8) for (value) |item| try conforms(p.child, item),
        .array => |a| if (a.child != u8) for (value) |item| try conforms(a.child, item),
        .@"union" => |u| if (u.tag_type != null) switch (value) {
            inline else => |payload| try conforms(@TypeOf(payload), payload),
        },
        else => {},
    }
}
