//! Routes, built at compile time. A route is `.{ method, pattern, handler }`.
//! A handler is `fn (*Context, ...) !Response`. After the context it takes,
//! in any order and each at most once: a params struct whose fields are the
//! pattern's `:names` (a name in one and not the other is a compile error),
//! `zg.Body(T)` and `zg.Query(T)` (see `extract.zig`).

const std = @import("std");
const http = @import("../http.zig");
const Context = @import("context.zig").Context;
const extract = @import("extract.zig");
const schema = @import("../schema.zig");

const log = std.log.scoped(.zglobe);

pub fn Router(comptime routes: anytype) type {
    inline for (routes) |r| checkRoute(r[1], r[2]);

    return struct {
        /// `dispatch`, with a handler's error answered as a 500 and logged.
        /// `error.Canceled` (the server shutting down) is passed on instead:
        /// a canceled request gets no answer. The server and `zg.testing`
        /// both answer through this.
        pub fn handle(ctx: *Context) error{Canceled}!http.Response {
            return dispatch(ctx) catch |err| {
                if (@as(anyerror, err) == error.Canceled) return error.Canceled;
                log.warn("{s} {s}: {t}", .{ @tagName(ctx.request.method), ctx.request.path, err });
                return .{ .status = .internal_server_error, .body = "Internal Server Error" };
            };
        }

        /// Run the first route that matches. No match is a 404; a path that
        /// matches with the wrong method is a 405 with `Allow`. A GET route
        /// also answers HEAD (the server sends no body).
        pub fn dispatch(ctx: *Context) !http.Response {
            var allowed: std.EnumSet(http.Method) = .empty;
            inline for (routes) |r| {
                if (try match(r[1], r[2], ctx)) |result| {
                    const method = ctx.request.method;
                    if (r[0] == method or (r[0] == .GET and method == .HEAD)) return result.call();
                    allowed.insert(r[0]);
                    if (r[0] == .GET) allowed.insert(.HEAD);
                }
            }
            if (allowed.count() == 0) return .{ .status = .not_found };

            var allow: std.ArrayList(u8) = .empty;
            var it = allowed.iterator();
            while (it.next()) |m| {
                if (allow.items.len > 0) try allow.appendSlice(ctx.arena, ", ");
                try allow.appendSlice(ctx.arena, @tagName(m));
            }
            return .{ .status = .method_not_allowed, .allow = allow.items };
        }
    };
}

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
/// query, each with every field error.
fn fill(comptime E: type, ctx: *Context) !union(enum) { ok: E, response: http.Response } {
    const result = switch (E.zg_extract) {
        .body => try schema.parse(E.Value, ctx.arena, ctx.request.body),
        .query => try schema.parseQuery(E.Value, ctx.arena, ctx.request.query),
    };
    return switch (result) {
        .ok => |v| .{ .ok = .{ .value = v } },
        .invalid => |errors| .{ .response = try ctx.jsonStatus(switch (E.zg_extract) {
            .body => .unprocessable_entity,
            .query => .bad_request,
        }, .{ .errors = errors }) },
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
