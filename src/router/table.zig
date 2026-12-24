//! Routes, built at compile time. A route is `.{ method, pattern, handler }`.
//! A handler is `fn (*Context, ...) !Response`. After the context it takes,
//! in any order and each at most once: a params struct whose fields are the
//! pattern's `:names` (a name in one and not the other is a compile error),
//! `zg.Body(T)` and `zg.Query(T)` (see `extract.zig`). Routes can be put in
//! groups with a prefix and middleware (see `group.zig`).

const std = @import("std");
const http = @import("../http.zig");
const Context = @import("context.zig").Context;
const extract = @import("extract.zig");
const schema = @import("../schema.zig");
const group = @import("group.zig");
const middleware = @import("middleware.zig");
const problem = @import("problem.zig");
const request_id = @import("request_id.zig");

pub fn Router(comptime routes: anytype) type {
    const flat = group.flatten("", &.{}, routes);
    comptime var chains: []const []const type = &.{};
    inline for (flat) |R| {
        checkRoute(R.pattern, R.handler);
        chains = chains ++ .{R.chain};
    }
    const not_found_chain = comptime middleware.common(chains);

    return struct {
        /// Give the request its id, `dispatch` it, answer an error as a
        /// problem (see `problem.zig`) and echo the id as `X-Request-Id`.
        /// The server and `zg.testing` both answer through this.
        pub fn handle(ctx: *Context) error{ Canceled, OutOfMemory }!http.Response {
            ctx.request_id = try request_id.of(ctx);
            var res = dispatch(ctx) catch |err| try problem.fromError(ctx, err);
            try res.addHeader(ctx.arena, "X-Request-Id", ctx.request_id);
            return res;
        }

        /// Run the first route that matches, inside its middleware. No match
        /// is a 404, run inside the middleware every route shares; a path
        /// that matches with the wrong method is a 405 with `Allow`, run
        /// inside the first matching route's middleware (so CORS can answer
        /// a preflight). A GET route also answers HEAD (the server sends no
        /// body).
        pub fn dispatch(ctx: *Context) !http.Response {
            var allowed: std.EnumSet(http.Method) = .empty;
            var first: ?usize = null;
            inline for (flat, 0..) |R, i| {
                if (try match(R.pattern, R.handler, ctx)) |result| {
                    const method = ctx.request.method;
                    if (R.method == method or (R.method == .GET and method == .HEAD))
                        return middleware.run(R.chain, ctx, result);
                    allowed.insert(R.method);
                    if (R.method == .GET) allowed.insert(.HEAD);
                    if (first == null) first = i;
                }
            }
            const missing: Missing = .{ .allowed = allowed };
            if (first) |f| inline for (flat, 0..) |R, i| if (i == f) return middleware.run(R.chain, ctx, missing);
            return middleware.run(not_found_chain, ctx, missing);
        }
    };
}

/// The answer when no route takes the request: a 404, or a 405 with `Allow`.
const Missing = struct {
    allowed: std.EnumSet(http.Method),

    pub fn run(m: Missing, ctx: *Context) !http.Response {
        if (m.allowed.count() == 0) return problem.problem(ctx, .not_found, null);
        var allow: std.ArrayList(u8) = .empty;
        var it = m.allowed.iterator();
        while (it.next()) |method| {
            if (allow.items.len > 0) try allow.appendSlice(ctx.arena, ", ");
            try allow.appendSlice(ctx.arena, @tagName(method));
        }
        var res = try problem.problem(ctx, .method_not_allowed, null);
        res.allow = allow.items;
        return res;
    }
};

fn segments(comptime pattern: []const u8) []const []const u8 {
    comptime {
        if (pattern.len == 0 or pattern[0] != '/') @compileError("route must start with '/': " ++ pattern);
        var out: []const []const u8 = &.{};
        var it = std.mem.splitScalar(u8, pattern[1..], '/');
        while (it.next()) |s| out = out ++ .{s};
        return out;
    }
}

/// The handler's arguments after the context.
fn Args(comptime handler: anytype) []const ?type {
    const args = @typeInfo(@TypeOf(handler)).@"fn".param_types;
    if (args.len == 0 or args[0] != *Context) @compileError("a handler's first argument is *zg.Context");
    return args[1..];
}

/// The path params struct, or void when the handler takes none.
fn Params(comptime handler: anytype) type {
    comptime var P: type = void;
    inline for (comptime Args(handler)) |A| if (comptime extract.kindOf(A.?) == null) {
        if (P != void) @compileError("a handler takes at most one params struct");
        P = A.?;
    };
    return P;
}

fn checkRoute(comptime pattern: []const u8, comptime handler: anytype) void {
    var kinds: std.EnumSet(extract.Kind) = .empty;
    for (Args(handler)) |A| if (extract.kindOf(A.?)) |k| {
        if (kinds.contains(k)) @compileError("route " ++ pattern ++ ": handler takes zg." ++ @tagName(k) ++ " twice");
        kinds.insert(k);
    };
    const P = Params(handler);
    var names: []const []const u8 = &.{};
    for (segments(pattern)) |s| if (s.len > 0 and s[0] == ':') {
        for (names) |n| if (std.mem.eql(u8, n, s[1..]))
            @compileError("route " ++ pattern ++ ": param '" ++ s[1..] ++ "' appears twice");
        names = names ++ .{s[1..]};
        if (P == void or !@hasField(P, s[1..]))
            @compileError("route " ++ pattern ++ ": handler has no param '" ++ s[1..] ++ "'");
    };
    // Names are distinct and each is a field, so equal counts mean every field is named.
    if (P != void and @typeInfo(P).@"struct".field_names.len != names.len)
        @compileError("route " ++ pattern ++ ": handler params do not match the pattern's :names");
}

/// Match the path against the pattern and parse params. `null` means no match,
/// including a param that does not parse (`/posts/abc` for a `u64` id).
fn match(comptime pattern: []const u8, comptime handler: anytype, ctx: *Context) !?Call(handler) {
    const P = Params(handler);
    const segs = comptime segments(pattern);
    var params: P = undefined;

    var it = std.mem.splitScalar(u8, ctx.request.path[1..], '/');
    inline for (segs) |s| {
        const got = it.next() orelse return null;
        if (comptime s.len > 0 and s[0] == ':') {
            const decoded = std.Uri.percentDecodeInPlace(try ctx.arena.dupe(u8, got));
            @field(params, s[1..]) = parseParam(@FieldType(P, s[1..]), decoded) orelse return null;
        } else if (!std.mem.eql(u8, s, got)) return null;
    }
    if (it.next() != null) return null;
    return .{ .ctx = ctx, .params = params };
}

fn Call(comptime handler: anytype) type {
    return struct {
        ctx: *Context,
        params: Params(handler),

        /// `call`, with an error answered here, inside the middleware, so
        /// afters (CORS headers, say) are on error answers too.
        pub fn run(c: @This(), ctx: *Context) !http.Response {
            return c.call() catch |err| problem.fromError(ctx, err);
        }

        /// Fill the handler's arguments and run it. An extractor that
        /// fails answers instead, so the handler never sees bad input.
        fn call(c: @This()) !http.Response {
            var args: std.meta.ArgsTuple(@TypeOf(handler)) = undefined;
            args[0] = c.ctx;
            inline for (comptime Args(handler), 1..) |A, i| {
                if (comptime extract.kindOf(A.?) == null) {
                    args[i] = c.params;
                } else switch (try fill(A.?, c.ctx)) {
                    .ok => |v| args[i] = v,
                    .response => |r| return r,
                }
            }
            return @call(.auto, handler, args);
        }
    };
}

/// Parse and validate an extractor's input: a 422 for a body, a 400 for a
/// query, each a problem with every field error in `errors`.
fn fill(comptime E: type, ctx: *Context) !union(enum) { ok: E, response: http.Response } {
    const result = switch (E.zg_extract) {
        .body => try schema.parse(E.Value, ctx.arena, ctx.request.body),
        .query => try schema.parseQuery(E.Value, ctx.arena, ctx.request.query),
    };
    return switch (result) {
        .ok => |v| .{ .ok = .{ .value = v } },
        .invalid => |errors| .{ .response = try problem.problem(ctx, switch (E.zg_extract) {
            .body => .unprocessable_entity,
            .query => .bad_request,
        }, errors) },
    };
}

/// A decoded string param is one path segment of text: no `/` or `\` (from
/// `%2F`, `%5C`), no NUL or control bytes, not `.` or `..`, valid UTF-8.
/// Anything else is a 404, so a handler never sees `../etc/passwd`.
fn isSafeSegment(s: []const u8) bool {
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (c < 0x20 or c == 0x7f or c == '/' or c == '\\') return false;
    return std.unicode.utf8ValidateSlice(s);
}

fn parseParam(comptime T: type, s: []const u8) ?T {
    if (s.len == 0) return null;
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, s, 10) catch null,
        .pointer => if (T == []const u8) (if (isSafeSegment(s)) s else null) else @compileError("param type must be an integer or []const u8"),
        else => @compileError("param type must be an integer or []const u8"),
    };
}
