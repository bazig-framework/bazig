const std = @import("std");
const bazig = @import("bazig");
const ts = @import("bazig_typescript");
const openapi = @import("root.zig");
const contract = bazig.contract;
const validation = bazig.validation;
const Writer = std.Io.Writer;

pub fn write(out: *Writer, comptime contracts: anytype) Writer.Error!void {
    const ops = comptime sorted(contracts);
    const plan = comptime openapi.Plan.of(ops);
    const modes = comptime modes: {
        var roots: []const type = &.{};
        for (ops) |C| for (openapi.replies(C.definition)) |r| if (openapi.payload(r.P) == .json) {
            roots = roots ++ .{r.P};
        };
        const outputs = ts.reach(roots);
        var list: [plan.types.len]ts.Mode = undefined;
        for (plan.types, 0..) |T, i| list[i] = if (std.mem.indexOfScalar(type, outputs, T) == null) .input else .output;
        checkNames(plan, ops);
        break :modes list;
    };
    try out.writeAll(runtime);
    for (plan.model.definitions, modes) |d, mode| try ts.writeDefinition(out, d, mode);
    inline for (ops) |C| try types(out, C.definition);
    try out.writeAll("\n/** Create a client. Every call returns a discriminated result; see `unwrap`. */\n");
    try out.writeAll("export function createClient(options: ClientOptions = {}) {\n  return {\n");
    inline for (ops) |C| try method(out, C.definition);
    try out.writeAll("  };\n}\n\nexport type Client = ReturnType<typeof createClient>;\n");
}

fn sorted(comptime contracts: anytype) []const type {
    var out: []const type = &.{};
    for (contracts) |C| {
        const at = for (out, 0..) |D, i| {
            if (std.mem.order(u8, C.definition.id, D.definition.id) == .lt) break i;
        } else out.len;
        out = out[0..at] ++ .{C} ++ out[at..];
    }
    return out;
}

const runtime_names = [_][]const u8{
    "ClientOptions", "CallOptions", "Upload",     "Success",        "HttpError",   "TransportFailure",
    "Cancelled",     "Unexpected",  "Failure",    "Outcome",        "ClientError", "unwrap",
    "createClient",  "Client",      "FieldError", "ProblemDetails", "ErrorCode",   "ValidationProblem",
    "Operation",     "Decode",      "Input",      "send",           "entries",     "failure",
};

fn checkNames(comptime plan: openapi.Plan, comptime ops: []const type) void {
    var names: []const []const u8 = &runtime_names;
    for (plan.model.definitions) |d| names = claim(names, d.name, "the type `" ++ d.name ++ "`");
    for (ops) |C| {
        const id = C.definition.id;
        names = claim(names, typeName(id, "Input"), "operation `" ++ id ++ "`");
        names = claim(names, typeName(id, "Result"), "operation `" ++ id ++ "`");
    }
}

fn claim(comptime names: []const []const u8, comptime name: []const u8, comptime what: []const u8) []const []const u8 {
    for (names) |n| if (std.mem.eql(u8, n, name))
        @compileError("bazig_openapi: " ++ what ++ " collides with the client name `" ++ name ++ "`");
    return names ++ .{name};
}

fn typeName(comptime id: []const u8, comptime suffix: []const u8) []const u8 {
    return &[_]u8{std.ascii.toUpper(id[0])} ++ id[1..] ++ suffix;
}

fn fieldCount(comptime T: type) usize {
    return @typeInfo(T).@"struct".field_names.len;
}

fn hasInput(comptime spec: contract.Spec) bool {
    return spec.body != .none or fieldCount(spec.params) + fieldCount(spec.query) + fieldCount(spec.headers) + fieldCount(spec.cookies) != 0;
}

fn required(comptime T: type, comptime i: usize) bool {
    const s = @typeInfo(T).@"struct";
    const F = s.field_types[i];
    return @typeInfo(F) != .optional and s.field_attrs[i].defaultValue(F) == null or
        validation.isRequired(validation.ruleFor(T, s.field_names[i]));
}

fn anyRequired(comptime T: type) bool {
    for (0..fieldCount(T)) |i| if (required(T, i)) return true;
    return false;
}

fn types(out: *Writer, comptime spec: contract.Spec) Writer.Error!void {
    if (comptime hasInput(spec)) {
        try out.print("\nexport interface {s} {{\n", .{comptime typeName(spec.id, "Input")});
        inline for (.{ .{ spec.params, "params" }, .{ spec.query, "query" }, .{ spec.headers, "headers" }, .{ spec.cookies, "cookies" } }) |pair| {
            const T = pair[0];
            if (comptime fieldCount(T) != 0) {
                try out.print("  {s}{s}: {{ ", .{ pair[1], if (comptime anyRequired(T)) "" else "?" });
                const s = @typeInfo(T).@"struct";
                inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                    try ts.property(out, name);
                    try out.writeAll(if (comptime required(T, i)) ": " else "?: ");
                    try ts.writeKind(out, comptime ts.kindOf(if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F));
                    try out.writeAll("; ");
                }
                try out.writeAll("};\n");
            }
        }
        switch (spec.body) {
            .none => {},
            .json, .form => |T| try out.print("  body: {s};\n", .{comptime ts.kindOf(T).ref}),
            .multipart => |T| try out.print("  body: {{ fields: {s}; file?: Upload }};\n", .{comptime ts.kindOf(T).ref}),
        }
        try out.writeAll("}\n");
    }
    try out.print("\nexport type {s} =\n", .{comptime typeName(spec.id, "Result")});
    inline for (comptime openapi.replies(spec)) |r| {
        try out.print("  | {s}<{d}, ", .{ if (r.code < 400) "Success" else "HttpError", r.code });
        switch (comptime openapi.payload(r.P)) {
            .none => try out.writeAll("undefined"),
            .binary => try out.writeAll("Blob"),
            .problem => try out.writeAll("ProblemDetails"),
            .legacy => try out.writeAll(r.P.legacy_schema),
            .json => try ts.writeKind(out, comptime ts.kindOf(r.P)),
        }
        try out.writeAll(">\n");
    }
    try out.writeAll("  | Failure;\n");
}

fn method(out: *Writer, comptime spec: contract.Spec) Writer.Error!void {
    const doc = comptime doc: {
        var lines: []const []const u8 = &.{};
        for (.{ spec.summary, spec.description }) |text| if (text.len != 0) {
            lines = lines ++ .{text};
        };
        if (spec.deprecated) lines = lines ++ .{"@deprecated"};
        break :doc lines;
    };
    if (doc.len != 0) {
        try out.writeAll("    /**\n");
        inline for (doc) |text| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                try out.writeAll("     *");
                if (line.len != 0) try out.writeAll(" ");
                // `*/` would end the comment.
                var rest = line;
                while (std.mem.indexOf(u8, rest, "*/")) |at| {
                    try out.print("{s}*\\/", .{rest[0..at]});
                    rest = rest[at + 2 ..];
                }
                try out.print("{s}\n", .{rest});
            }
        }
        try out.writeAll("     */\n");
    }
    const result = comptime typeName(spec.id, "Result");
    if (comptime hasInput(spec)) {
        const input = comptime typeName(spec.id, "Input");
        const optional = comptime spec.body == .none and !anyRequired(spec.params) and !anyRequired(spec.query) and
            !anyRequired(spec.headers) and !anyRequired(spec.cookies);
        try out.print("    {s}: (input{s}: {s}, call?: CallOptions) =>\n", .{ spec.id, if (optional) "?" else "", input });
        try out.print("      send<{s}>(options, ", .{result});
    } else {
        try out.print("    {s}: (call?: CallOptions) =>\n", .{spec.id});
        try out.print("      send<{s}>(options, ", .{result});
    }
    try out.print("{{ method: \"{s}\", path: {f}, ", .{ comptime @tagName(spec.method), std.json.fmt(comptime openapi.pathOf(spec.path), .{}) });
    if (spec.body != .none) try out.writeAll("body: \"" ++ @tagName(spec.body) ++ "\", ");
    try out.writeAll("responses: { ");
    inline for (comptime openapi.replies(spec), 0..) |r, i| {
        if (i != 0) try out.writeAll(", ");
        try out.print("{d}: \"{s}\"", .{ r.code, switch (comptime openapi.payload(r.P)) {
            .none => "none",
            .binary => "binary",
            .problem, .legacy, .json => "json",
        } });
    }
    try out.print(" }} }}, {s}, call),\n", .{if (comptime hasInput(spec)) "input" else "undefined"});
}

const runtime =
    \\// Generated by Bazig. Do not edit.
    \\
    \\/** Settings shared by every call. */
    \\export interface ClientOptions {
    \\  /** Prefix for every path, such as `https://api.example.com`. Empty means the page origin. */
    \\  baseUrl?: string;
    \\  /** The transport, the global `fetch` by default. */
    \\  fetch?: (request: Request) => Promise<Response>;
    \\  /** Headers for every request. A function is called once per request. */
    \\  headers?: HeadersInit | (() => HeadersInit | Promise<HeadersInit>);
    \\  /** `same-origin` by default. */
    \\  credentials?: RequestCredentials;
    \\  /** A token sent with unsafe methods in `header` (`X-CSRF-Token`), and as `_csrf` in form and multipart bodies. */
    \\  csrf?: { token: () => string | null | undefined | Promise<string | null | undefined>; header?: string };
    \\  /** Runs before each request, for example to add credentials. May return a replacement. */
    \\  onRequest?: (request: Request) => Request | void | Promise<Request | void>;
    \\}
    \\
    \\/** Settings for one call. */
    \\export interface CallOptions {
    \\  signal?: AbortSignal;
    \\  headers?: HeadersInit;
    \\}
    \\
    \\/** The file part of a multipart body. */
    \\export interface Upload {
    \\  field: string;
    \\  blob: Blob;
    \\  filename?: string;
    \\}
    \\
    \\/** A declared status below 400. */
    \\export interface Success<S extends number, T> {
    \\  readonly ok: true;
    \\  readonly kind: "success";
    \\  readonly status: S;
    \\  readonly data: T;
    \\  readonly response: Response;
    \\}
    \\
    \\/** A declared status of 400 or above. */
    \\export interface HttpError<S extends number, T> {
    \\  readonly ok: false;
    \\  readonly kind: "error";
    \\  readonly status: S;
    \\  readonly data: T;
    \\  readonly response: Response;
    \\}
    \\
    \\/** The request could not be built or sent, or the connection failed. */
    \\export interface TransportFailure {
    \\  readonly ok: false;
    \\  readonly kind: "transport";
    \\  readonly error: unknown;
    \\}
    \\
    \\/** The call's signal aborted it. */
    \\export interface Cancelled {
    \\  readonly ok: false;
    \\  readonly kind: "cancelled";
    \\  readonly error: unknown;
    \\}
    \\
    \\/** An undeclared status, or a body that does not match the declared media type. */
    \\export interface Unexpected {
    \\  readonly ok: false;
    \\  readonly kind: "unexpected";
    \\  readonly status: number;
    \\  readonly response: Response;
    \\  readonly error?: unknown;
    \\}
    \\
    \\export type Failure = TransportFailure | Cancelled | Unexpected;
    \\export type Outcome = Success<number, unknown> | HttpError<number, unknown> | Failure;
    \\
    \\/** Thrown by `unwrap` with the result that was not a success. */
    \\export class ClientError extends Error {
    \\  readonly result: Exclude<Outcome, { ok: true }>;
    \\
    \\  constructor(result: Exclude<Outcome, { ok: true }>) {
    \\    super(
    \\      result.kind === "transport" ? "Request failed"
    \\        : result.kind === "cancelled" ? "Request cancelled"
    \\        : `${result.kind === "error" ? "HTTP" : "Unexpected response with HTTP"} ${result.status}`,
    \\      { cause: "error" in result ? result.error : undefined },
    \\    );
    \\    this.name = "ClientError";
    \\    this.result = result;
    \\  }
    \\}
    \\
    \\/** The data of a successful result. Anything else throws a `ClientError`. */
    \\export async function unwrap<R extends Outcome>(result: R | Promise<R>): Promise<Extract<R, { ok: true }>["data"]> {
    \\  const settled: Outcome = await result;
    \\  if (settled.ok) return settled.data as Extract<R, { ok: true }>["data"];
    \\  throw new ClientError(settled);
    \\}
    \\
    \\/** One problem with a decoded input. */
    \\export interface FieldError {
    \\  in: "path" | "query" | "header" | "cookie" | "body";
    \\  field: string;
    \\  code: string;
    \\  params?: { min?: number; max?: number };
    \\  message?: string;
    \\}
    \\
    \\/** An RFC 9457 Problem Details body. */
    \\export interface ProblemDetails {
    \\  type: string;
    \\  title: string;
    \\  status: number;
    \\  detail?: string;
    \\  instance?: string;
    \\  code?: string;
    \\  errors?: FieldError[];
    \\}
    \\
    \\/** A legacy reply to invalid input. */
    \\export interface ValidationProblem {
    \\  field: string;
    \\  code: string;
    \\}
    \\
    \\/** A legacy reply to an undecodable body. */
    \\export interface ErrorCode {
    \\  code: string;
    \\}
    \\
    \\type Decode = "json" | "binary" | "none";
    \\
    \\interface Operation {
    \\  method: string;
    \\  path: string;
    \\  body?: "json" | "form" | "multipart";
    \\  responses: Record<number, Decode>;
    \\}
    \\
    \\interface Input {
    \\  params?: Record<string, unknown>;
    \\  query?: Record<string, unknown>;
    \\  headers?: Record<string, unknown>;
    \\  cookies?: Record<string, unknown>;
    \\  body?: unknown;
    \\}
    \\
    \\// Absent values are omitted. In forms, as with a checkbox, `false` is too.
    \\function entries(values: Record<string, unknown> | undefined, form = false): [string, string][] {
    \\  const out: [string, string][] = [];
    \\  for (const [name, value] of Object.entries(values ?? {})) {
    \\    if (value !== undefined && value !== null && !(form && value === false)) out.push([name, String(value)]);
    \\  }
    \\  return out;
    \\}
    \\
    \\function failure(error: unknown, signal: AbortSignal | undefined): TransportFailure | Cancelled {
    \\  const aborted = signal?.aborted || (error as { name?: unknown } | null)?.name === "AbortError";
    \\  return { ok: false, kind: aborted ? "cancelled" : "transport", error };
    \\}
    \\
    \\async function send<R extends Outcome>(options: ClientOptions, op: Operation, given: object | undefined, call: CallOptions | undefined): Promise<R> {
    \\  const input = (given ?? {}) as Input;
    \\  const redirects = Object.keys(op.responses).filter((status) => status[0] === "3");
    \\  let response: Response;
    \\  try {
    \\    const path = op.path.replace(/\{([^}]+)\}/g, (_, name: string) => encodeURIComponent(String(input.params?.[name])));
    \\    const query = new URLSearchParams(entries(input.query)).toString();
    \\    const headers = new Headers(typeof options.headers === "function" ? await options.headers() : options.headers);
    \\    for (const [name, value] of entries(input.headers)) headers.set(name, value);
    \\    const cookies = entries(input.cookies).map(([name, value]) => `${name}=${value}`).join("; ");
    \\    if (cookies) headers.set("cookie", cookies);
    \\    new Headers(call?.headers).forEach((value, name) => headers.set(name, value));
    \\    const unsafe = !["GET", "HEAD", "OPTIONS", "TRACE"].includes(op.method);
    \\    const token = unsafe && options.csrf ? await options.csrf.token() : null;
    \\    if (token) headers.set(options.csrf?.header ?? "X-CSRF-Token", token);
    \\    let body: BodyInit | null = null;
    \\    if (op.body === "json") {
    \\      headers.set("content-type", "application/json");
    \\      body = JSON.stringify(input.body);
    \\    } else if (op.body === "form") {
    \\      const form = new URLSearchParams(entries(input.body as Record<string, unknown>, true));
    \\      if (token) form.set("_csrf", token);
    \\      body = form;
    \\    } else if (op.body === "multipart") {
    \\      const { fields, file } = input.body as { fields: Record<string, unknown>; file?: Upload };
    \\      const form = new FormData();
    \\      for (const [name, value] of entries(fields, true)) form.append(name, value);
    \\      if (token) form.set("_csrf", token);
    \\      if (file) form.append(file.field, file.blob, file.filename);
    \\      body = form;
    \\    }
    \\    const url = (options.baseUrl ?? "").replace(/\/+$/, "") + path + (query ? "?" + query : "");
    \\    let request = new Request(url, {
    \\      method: op.method,
    \\      headers,
    \\      body,
    \\      signal: call?.signal ?? null,
    \\      credentials: options.credentials ?? "same-origin",
    \\      // Declared redirects are results, so they are not followed.
    \\      redirect: redirects.length ? "manual" : "follow",
    \\    });
    \\    request = (await options.onRequest?.(request)) ?? request;
    \\    response = await (options.fetch ?? fetch)(request);
    \\  } catch (error) {
    \\    return failure(error, call?.signal) as R;
    \\  }
    \\  // Browsers hide manual redirects; one declared redirect status is still unambiguous.
    \\  const status = response.type === "opaqueredirect" && redirects.length === 1 ? Number(redirects[0]) : response.status;
    \\  const decode = op.responses[status];
    \\  if (decode === undefined) return { ok: false, kind: "unexpected", status: response.status, response } as R;
    \\  let data: unknown;
    \\  try {
    \\    if (decode === "json") {
    \\      const type = response.headers.get("content-type") ?? "";
    \\      if (!/^application\/([\w.-]+\+)?json\s*(;|$)/i.test(type)) throw new TypeError(`Expected JSON, received "${type}"`);
    \\      data = await response.json();
    \\    } else if (decode === "binary") {
    \\      data = await response.blob();
    \\    }
    \\  } catch (error) {
    \\    if (call?.signal?.aborted) return failure(error, call.signal) as R;
    \\    return { ok: false, kind: "unexpected", status: response.status, response, error } as R;
    \\  }
    \\  return { ok: status < 400, kind: status < 400 ? "success" : "error", status, data, response } as R;
    \\}
    \\
;
