const std = @import("std");
const bazig = @import("bazig");
const ts = @import("bazig_typescript");
const contract = bazig.contract;
const validation = bazig.validation;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;

pub const version = "3.1.1";

pub const Info = struct {
    title: []const u8,
    version: []const u8,
    description: []const u8 = "",
    servers: []const []const u8 = &.{},
};

pub const Error = Writer.Error || error{ OutOfMemory, InvalidJson };

/// `gpa` holds temporary copies of parsed annotations and is empty again on return.
pub fn write(gpa: Allocator, out: *Writer, comptime info: Info, comptime contracts: anytype) Error!void {
    const plan = comptime Plan.of(contracts);
    var w: Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try w.beginObject();
    try w.objectField("openapi");
    try w.write(version);
    try w.objectField("info");
    try w.beginObject();
    try w.objectField("title");
    try w.write(info.title);
    if (info.description.len != 0) {
        try w.objectField("description");
        try w.write(info.description);
    }
    try w.objectField("version");
    try w.write(info.version);
    try w.endObject();
    if (info.servers.len != 0) {
        try w.objectField("servers");
        try w.beginArray();
        for (info.servers) |url| {
            try w.beginObject();
            try w.objectField("url");
            try w.write(url);
            try w.endObject();
        }
        try w.endArray();
    }

    try w.objectField("paths");
    try w.beginObject();
    inline for (plan.paths) |path| {
        try w.objectField(path);
        try w.beginObject();
        inline for (methods) |m| inline for (contracts) |C| {
            if (comptime C.definition.method == m and std.mem.eql(u8, pathOf(C.definition.path), path)) {
                try w.objectField(comptime methodName(m));
                try operation(&w, gpa, C.definition);
            }
        };
        try w.endObject();
    }
    try w.endObject();

    try w.objectField("components");
    try w.beginObject();
    if (plan.schemas.len != 0) {
        try w.objectField("schemas");
        try w.beginObject();
        inline for (plan.schemas) |entry| {
            try w.objectField(entry.name);
            switch (entry.source) {
                .builtin => |text| try raw(&w, gpa, text),
                .named => |i| try definition(&w, gpa, plan.types[i], plan.model.definitions[i]),
            }
        }
        try w.endObject();
    }
    if (plan.security.len != 0) {
        try w.objectField("securitySchemes");
        try w.beginObject();
        inline for (plan.security) |s| {
            try w.objectField(s.name);
            try securityScheme(&w, s.scheme);
        }
        try w.endObject();
    }
    try w.endObject();
    try w.endObject();
    try out.writeAll("\n");
}

pub const writeClient = @import("client.zig").write;

pub const diff = @import("diff.zig").diff;
pub const DiffError = @import("diff.zig").Error;

pub const Exposure = enum {
    development,
    always,
};

pub const Serve = struct {
    path: []const u8 = "/openapi.json",
    expose: Exposure = .development,
};

/// Each request renders the document into request storage.
pub fn serve(app: *bazig.Application, comptime info: Info, comptime contracts: anytype, options: Serve) !bool {
    if (options.expose == .development and !app.config.development) return false;
    try app.get(options.path, struct {
        fn handle(ctx: *bazig.Context) anyerror!void {
            var out: Writer.Allocating = .init(ctx.allocator());
            try write(ctx.allocator(), &out.writer, info, contracts);
            try ctx.response.sendAs(.ok, out.written(), "application/json", null);
        }
    }.handle);
    return true;
}

const methods = [_]std.http.Method{ .GET, .PUT, .POST, .DELETE, .OPTIONS, .HEAD, .PATCH, .TRACE };

fn methodName(comptime m: std.http.Method) []const u8 {
    comptime {
        var lower: [@tagName(m).len]u8 = undefined;
        _ = std.ascii.lowerString(&lower, @tagName(m));
        const frozen = lower;
        return &frozen;
    }
}

pub fn pathOf(comptime path: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        var parts = std.mem.splitScalar(u8, path, '/');
        var first = true;
        while (parts.next()) |part| {
            if (!first) out = out ++ "/";
            first = false;
            out = out ++ if (part.len > 1 and part[0] == ':') "{" ++ part[1..] ++ "}" else part;
        }
        return out;
    }
}

const Entry = struct {
    name: []const u8,
    source: union(enum) { named: usize, builtin: []const u8 },
};

pub const Plan = struct {
    paths: []const []const u8,
    types: []const type,
    model: ts.Model,
    schemas: []const Entry,
    security: []const contract.Security,

    pub fn of(comptime contracts: anytype) Plan {
        comptime {
            @setEvalBranchQuota(200_000);
            var paths: []const []const u8 = &.{};
            var roots: []const type = &.{};
            var security: []const contract.Security = &.{};
            var problems = false;
            var legacy_field = false;
            var legacy_code = false;
            for (contracts, 0..) |C, i| {
                const spec: contract.Spec = C.definition;
                if (std.mem.indexOfScalar(std.http.Method, &methods, spec.method) == null)
                    @compileError(spec.id ++ ": OpenAPI cannot describe " ++ @tagName(spec.method));
                for (0..i) |j| {
                    const D = contracts[j];
                    if (std.mem.eql(u8, D.definition.id, spec.id)) @compileError("duplicate operation id `" ++ spec.id ++ "`");
                    if (D.definition.method == spec.method and std.mem.eql(u8, pathOf(D.definition.path), pathOf(spec.path)))
                        @compileError(spec.id ++ " and " ++ D.definition.id ++ " both describe " ++ @tagName(spec.method) ++ " " ++ pathOf(spec.path));
                }
                paths = insert(paths, pathOf(spec.path));
                for (.{ spec.params, spec.query, spec.headers, spec.cookies }) |T| roots = roots ++ @typeInfo(T).@"struct".field_types;
                switch (spec.body) {
                    .none => {},
                    inline else => |T| roots = roots ++ .{T},
                }
                for (@typeInfo(spec.responses).@"union".field_types) |P| switch (payload(P)) {
                    .json => roots = roots ++ .{P},
                    .problem => problems = true,
                    .none, .binary, .legacy => {},
                };
                for (implicit(spec)) |code| if (!declared(spec, code)) {
                    if (spec.problems == .rfc9457) problems = true else if (code == 400 or code == 415) legacy_code = true else legacy_field = true;
                };
                for (spec.security) |s| security = addScheme(security, s);
            }
            const types = ts.reach(roots);
            const m = ts.model(types);
            var schemas: []const Entry = &.{};
            for (m.definitions, 0..) |d, i| schemas = schemas ++ .{Entry{ .name = d.name, .source = .{ .named = i } }};
            if (problems) schemas = schemas ++ .{
                Entry{ .name = "ProblemDetails", .source = .{ .builtin = problem_details } },
                Entry{ .name = "FieldError", .source = .{ .builtin = field_error } },
            };
            if (legacy_field) schemas = schemas ++ .{Entry{ .name = "ValidationProblem", .source = .{ .builtin = validation_problem } }};
            if (legacy_code) schemas = schemas ++ .{Entry{ .name = "ErrorCode", .source = .{ .builtin = error_code } }};
            for (schemas, 0..) |e, i| for (schemas[0..i]) |f| if (std.mem.eql(u8, e.name, f.name))
                @compileError("bazig_openapi: a declared type collides with the built-in schema `" ++ e.name ++ "`");
            return .{ .paths = paths, .types = types, .model = m, .schemas = sortEntries(schemas), .security = security };
        }
    }
};

fn insert(comptime list: []const []const u8, comptime item: []const u8) []const []const u8 {
    for (list, 0..) |existing, i| switch (std.mem.order(u8, item, existing)) {
        .eq => return list,
        .lt => return list[0..i] ++ .{item} ++ list[i..],
        .gt => {},
    };
    return list ++ .{item};
}

fn sortEntries(comptime entries: []const Entry) []const Entry {
    var out: []const Entry = &.{};
    for (entries) |e| {
        const at = for (out, 0..) |existing, i| {
            if (std.mem.order(u8, e.name, existing.name) == .lt) break i;
        } else out.len;
        out = out[0..at] ++ .{e} ++ out[at..];
    }
    return out;
}

fn addScheme(comptime list: []const contract.Security, comptime s: contract.Security) []const contract.Security {
    for (list, 0..) |existing, i| switch (std.mem.order(u8, s.name, existing.name)) {
        .eq => {
            if (!sameScheme(existing.scheme, s.scheme)) @compileError("security scheme `" ++ s.name ++ "` is declared with two different definitions");
            return list;
        },
        .lt => return list[0..i] ++ .{s} ++ list[i..],
        .gt => {},
    };
    return list ++ .{s};
}

fn sameScheme(comptime a: contract.Security.Scheme, comptime b: contract.Security.Scheme) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .api_key => |k| k.in == b.api_key.in and std.mem.eql(u8, k.name, b.api_key.name),
        inline else => |text, tag| std.mem.eql(u8, text, @field(b, @tagName(tag))),
    };
}

pub const Payload = enum { none, json, problem, binary, legacy };

pub fn payload(comptime P: type) Payload {
    if (P == void) return .none;
    if (P == contract.ProblemDetails) return .problem;
    if (@typeInfo(P) == .@"struct" and @hasDecl(P, "media_type") and P == contract.Binary(P.media_type)) return .binary;
    if (@typeInfo(P) == .@"struct" and @hasDecl(P, "legacy_schema")) return .legacy;
    return .json;
}

fn implicit(comptime spec: contract.Spec) []const u16 {
    const fields = struct {
        fn count(comptime T: type) usize {
            return @typeInfo(T).@"struct".field_names.len;
        }
    }.count;
    var out: []const u16 = &.{};
    const query = fields(spec.query) != 0;
    if (query or spec.body == .json or spec.body == .form) out = out ++ .{400};
    if (fields(spec.params) != 0) out = out ++ .{404};
    if (spec.body != .none) out = out ++ .{415};
    if (query or fields(spec.headers) != 0 or fields(spec.cookies) != 0 or spec.body != .none) out = out ++ .{422};
    return out;
}

fn declared(comptime spec: contract.Spec, comptime code: u16) bool {
    for (@typeInfo(spec.responses).@"union".field_names) |name| if (@backingInt(@field(std.http.Status, name)) == code) return true;
    return false;
}

fn operation(w: *Stringify, gpa: Allocator, comptime spec: contract.Spec) Error!void {
    try w.beginObject();
    try w.objectField("operationId");
    try w.write(spec.id);
    inline for (.{ "summary", "description" }) |key| if (@field(spec, key).len != 0) {
        try w.objectField(key);
        try w.write(@field(spec, key));
    };
    if (spec.tags.len != 0) {
        try w.objectField("tags");
        try w.write(spec.tags);
    }
    if (spec.deprecated) {
        try w.objectField("deprecated");
        try w.write(true);
    }
    const inputs = .{ .{ spec.params, "path" }, .{ spec.query, "query" }, .{ spec.headers, "header" }, .{ spec.cookies, "cookie" } };
    if (comptime count: {
        var n = 0;
        for (inputs) |pair| n += @typeInfo(pair[0]).@"struct".field_names.len;
        break :count n != 0;
    }) {
        try w.objectField("parameters");
        try w.beginArray();
        inline for (inputs) |pair| try parameters(w, gpa, pair[0], pair[1]);
        try w.endArray();
    }
    switch (spec.body) {
        .none => {},
        inline else => |T, tag| {
            try w.objectField("requestBody");
            try w.beginObject();
            try w.objectField("required");
            try w.write(true);
            try w.objectField("content");
            try w.beginObject();
            try w.objectField(switch (tag) {
                .json => "application/json",
                .form => "application/x-www-form-urlencoded",
                .multipart => "multipart/form-data",
                .none => unreachable,
            });
            try w.beginObject();
            try w.objectField("schema");
            try w.beginObject();
            try ref(w, comptime refName(T));
            if (tag == .multipart) {
                try w.objectField("description");
                try w.write("Text fields, and at most one file part under any field name.");
            }
            try w.endObject();
            try w.endObject();
            try w.endObject();
            try w.endObject();
        },
    }
    try responses(w, spec);
    if (spec.security.len != 0) {
        try w.objectField("security");
        try w.beginArray();
        inline for (spec.security) |s| {
            try w.beginObject();
            try w.objectField(s.name);
            try w.write(s.scopes);
            try w.endObject();
        }
        try w.endArray();
    }
    try w.endObject();
}

fn refName(comptime T: type) []const u8 {
    return ts.kindOf(T).ref;
}

fn ref(w: *Stringify, comptime name: []const u8) Error!void {
    try w.objectField("$ref");
    try w.write("#/components/schemas/" ++ name);
}

fn parameters(w: *Stringify, gpa: Allocator, comptime T: type, comptime in: []const u8) Error!void {
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, s.field_types, s.field_attrs, 0..) |name, F, attrs, i| {
        const note = comptime annotation(T, name);
        try w.beginObject();
        try w.objectField("name");
        try w.write(name);
        try w.objectField("in");
        try w.write(in);
        if (note.description.len != 0) {
            try w.objectField("description");
            try w.write(note.description);
        }
        try w.objectField("required");
        try w.write(comptime @typeInfo(F) != .optional and attrs.defaultValue(F) == null or validation.isRequired(validation.ruleFor(T, name)));
        if (note.deprecated) {
            try w.objectField("deprecated");
            try w.write(true);
        }
        try w.objectField("schema");
        try property(w, gpa, T, i, comptime ts.kindOf(if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F));
        try w.endObject();
    }
}

pub const Reply = struct { code: u16, P: type };

pub fn replies(comptime spec: contract.Spec) []const Reply {
    comptime {
        var list: []const Reply = &.{};
        const u = @typeInfo(spec.responses).@"union";
        for (u.field_names, u.field_types) |name, P| list = list ++ .{Reply{ .code = @backingInt(@field(std.http.Status, name)), .P = P }};
        for (implicit(spec)) |code| if (!declared(spec, code)) {
            list = list ++ .{Reply{ .code = code, .P = if (spec.problems == .rfc9457) contract.ProblemDetails else Legacy(code) }};
        };
        var sorted: []const Reply = &.{};
        for (list) |item| {
            const at = for (sorted, 0..) |existing, i| {
                if (item.code < existing.code) break i;
            } else sorted.len;
            sorted = sorted[0..at] ++ .{item} ++ sorted[at..];
        }
        return sorted;
    }
}

fn responses(w: *Stringify, comptime spec: contract.Spec) Error!void {
    const items = comptime replies(spec);
    try w.objectField("responses");
    try w.beginObject();
    inline for (items) |item| {
        try w.objectField(std.fmt.comptimePrint("{d}", .{item.code}));
        try w.beginObject();
        try w.objectField("description");
        try w.write(comptime (@as(std.http.Status, @fromBackingInt(@intCast(item.code))).phrase() orelse "Response"));
        const media: ?[]const u8, const schema: ?[]const u8 = comptime switch (payload(item.P)) {
            .none => .{ null, null },
            .problem => .{ "application/problem+json", "ProblemDetails" },
            .binary => .{ item.P.media_type, null },
            .legacy => .{ "application/json", item.P.legacy_schema },
            .json => .{ "application/json", "" },
        };
        if (media) |m| {
            try w.objectField("content");
            try w.beginObject();
            try w.objectField(m);
            try w.beginObject();
            if (schema) |name| {
                try w.objectField("schema");
                if (name.len != 0) {
                    try w.beginObject();
                    try ref(w, name);
                    try w.endObject();
                } else try kindSchema(w, comptime ts.kindOf(item.P), "");
            }
            try w.endObject();
            try w.endObject();
        }
        try w.endObject();
    }
    try w.endObject();
}

fn Legacy(comptime code: u16) type {
    return struct {
        pub const legacy_schema = if (code == 400 or code == 415) "ErrorCode" else "ValidationProblem";
    };
}

fn annotation(comptime T: type, comptime name: []const u8) contract.Annotation {
    var out: contract.Annotation = .{};
    if (@hasDecl(T, "schema") and @hasField(@TypeOf(T.schema), name)) {
        const given = @field(T.schema, name);
        for (@typeInfo(@TypeOf(given)).@"struct".field_names) |key| @field(out, key) = @field(given, key);
    }
    return out;
}

fn property(w: *Stringify, gpa: Allocator, comptime T: type, comptime i: usize, comptime kind: ts.Kind) Error!void {
    const s = @typeInfo(T).@"struct";
    const name = s.field_names[i];
    const F = s.field_types[i];
    const note = comptime annotation(T, name);
    if (note.override) |text| return raw(w, gpa, text);
    try w.beginObject();
    try keywords(w, kind, note.format);
    const rule = validation.ruleFor(T, name);
    const string = (if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F) == []const u8;
    inline for (.{ .{ "min", "minimum", "x-bazig-min-bytes" }, .{ "max", "maximum", "x-bazig-max-bytes" } }) |keys| {
        if (@hasField(@TypeOf(rule), keys[0])) {
            try w.objectField(if (string) keys[2] else keys[1]);
            try w.write(@field(rule, keys[0]));
        }
    }
    if (note.description.len != 0) {
        try w.objectField("description");
        try w.write(note.description);
    }
    if (comptime s.field_attrs[i].defaultValue(F)) |value| if (@typeInfo(F) != .optional or value != null) {
        try w.objectField("default");
        try w.write(value);
    };
    if (note.example) |text| {
        try w.objectField("examples");
        try w.beginArray();
        try raw(w, gpa, text);
        try w.endArray();
    }
    if (note.deprecated) {
        try w.objectField("deprecated");
        try w.write(true);
    }
    try w.endObject();
}

fn raw(w: *Stringify, gpa: Allocator, text: []const u8) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{ .parse_numbers = false }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        std.log.warn("bazig_openapi: schema annotation is not JSON: {s}", .{text});
        return error.InvalidJson;
    };
    try w.write(value);
}

fn primitive(kind: ts.Kind) ?[]const u8 {
    return switch (kind) {
        .boolean => "boolean",
        .integer => "integer",
        .float => "number",
        .string => "string",
        else => null,
    };
}

fn derivedFormat(kind: ts.Kind) []const u8 {
    return switch (kind) {
        .integer => |i| if (i.signed and i.bits == 32) "int32" else if (i.signed and i.bits == 64) "int64" else "",
        .float => |bits| if (bits == 32) "float" else if (bits == 64) "double" else "",
        else => "",
    };
}

fn kindSchema(w: *Stringify, kind: ts.Kind, format: []const u8) Error!void {
    try w.beginObject();
    try keywords(w, kind, format);
    try w.endObject();
}

fn keywords(w: *Stringify, kind: ts.Kind, format: []const u8) Error!void {
    const base = if (kind == .nullable) kind.nullable.* else kind;
    if (primitive(base)) |name| {
        try w.objectField("type");
        if (kind == .nullable) {
            try w.beginArray();
            try w.write(name);
            try w.write("null");
            try w.endArray();
        } else try w.write(name);
        const f = if (format.len != 0) format else derivedFormat(base);
        if (f.len != 0) {
            try w.objectField("format");
            try w.write(f);
        }
        return;
    }
    switch (kind) {
        .nullable => |child| {
            try w.objectField("anyOf");
            try w.beginArray();
            try kindSchema(w, child.*, "");
            try w.beginObject();
            try w.objectField("type");
            try w.write("null");
            try w.endObject();
            try w.endArray();
        },
        .ref => |name| {
            try w.objectField("$ref");
            try w.print("\"#/components/schemas/{s}\"", .{name});
        },
        .array => |child| {
            try w.objectField("type");
            try w.write("array");
            try w.objectField("items");
            try kindSchema(w, child.*, "");
        },
        .tuple => |items| {
            try w.objectField("type");
            try w.write("array");
            try w.objectField("prefixItems");
            try w.beginArray();
            for (items) |item| try kindSchema(w, item, "");
            try w.endArray();
            try w.objectField("items");
            try w.write(false);
            try w.objectField("minItems");
            try w.write(items.len);
        },
        else => unreachable,
    }
    if (format.len != 0) {
        try w.objectField("format");
        try w.write(format);
    }
}

fn definition(w: *Stringify, gpa: Allocator, comptime T: type, comptime d: ts.Definition) Error!void {
    try w.beginObject();
    switch (d.shape) {
        .object => |fields| {
            try w.objectField("type");
            try w.write("object");
            try w.objectField("properties");
            try w.beginObject();
            inline for (fields, 0..) |f, i| {
                try w.objectField(f.name);
                try property(w, gpa, T, i, f.kind);
            }
            try w.endObject();
            const required = comptime required: {
                var names: []const []const u8 = &.{};
                for (fields) |f| if (!f.default or validation.isRequired(validation.ruleFor(T, f.name))) {
                    names = names ++ .{f.name};
                };
                break :required names;
            };
            if (required.len != 0) {
                try w.objectField("required");
                try w.write(required);
            }
        },
        .enumeration => |names| {
            try w.objectField("type");
            try w.write("string");
            try w.objectField("enum");
            try w.write(names);
        },
        .tagged => |variants| {
            try w.objectField("oneOf");
            try w.beginArray();
            inline for (variants) |v| {
                try w.beginObject();
                try w.objectField("type");
                try w.write("object");
                try w.objectField("properties");
                try w.beginObject();
                try w.objectField(v.name);
                if (v.payload) |kind| try kindSchema(w, kind, "") else try raw(w, gpa, empty_object);
                try w.endObject();
                try w.objectField("required");
                try w.write(&[_][]const u8{v.name});
                try w.objectField("additionalProperties");
                try w.write(false);
                try w.endObject();
            }
            try w.endArray();
        },
    }
    try w.endObject();
}

const empty_object =
    \\{ "type": "object", "maxProperties": 0 }
;

const problem_details =
    \\{ "type": "object", "description": "RFC 9457 Problem Details", "properties": { "type": { "type": "string", "format": "uri-reference" }, "title": { "type": "string" }, "status": { "type": "integer" }, "detail": { "type": "string" }, "instance": { "type": "string" }, "code": { "type": "string" }, "errors": { "type": "array", "items": { "$ref": "#/components/schemas/FieldError" } } }, "required": ["type", "title", "status"] }
;
const field_error =
    \\{ "type": "object", "properties": { "in": { "type": "string", "enum": ["path", "query", "header", "cookie", "body"] }, "field": { "type": "string" }, "code": { "type": "string" }, "params": { "type": "object", "properties": { "min": { "type": "integer" }, "max": { "type": "integer" } } }, "message": { "type": "string" } }, "required": ["in", "field", "code"] }
;
const validation_problem =
    \\{ "type": "object", "properties": { "field": { "type": "string" }, "code": { "type": "string" } }, "required": ["field", "code"] }
;
const error_code =
    \\{ "type": "object", "properties": { "code": { "type": "string" } }, "required": ["code"] }
;

fn securityScheme(w: *Stringify, comptime scheme: contract.Security.Scheme) Error!void {
    try w.beginObject();
    switch (scheme) {
        .session => |cookie| try apiKey(w, "cookie", cookie),
        .api_key => |k| try apiKey(w, @tagName(k.in), k.name),
        .bearer => |format| {
            try w.objectField("type");
            try w.write("http");
            try w.objectField("scheme");
            try w.write("bearer");
            if (format.len != 0) {
                try w.objectField("bearerFormat");
                try w.write(format);
            }
        },
        .custom => |description| {
            // OpenAPI has no free-form type; `http` with a private scheme name is the closest.
            try w.objectField("type");
            try w.write("http");
            try w.objectField("scheme");
            try w.write("custom");
            try w.objectField("description");
            try w.write(description);
        },
    }
    try w.endObject();
}

fn apiKey(w: *Stringify, in: []const u8, name: []const u8) Error!void {
    try w.objectField("type");
    try w.write("apiKey");
    try w.objectField("in");
    try w.write(in);
    try w.objectField("name");
    try w.write(name);
}
