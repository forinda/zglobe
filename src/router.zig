//! Routes, built at compile time. A route is `.{ method, pattern, handler }`.
//! A handler is `fn (*Context) !Response` or `fn (*Context, Params) !Response`,
//! where `Params` is a struct whose fields are the pattern's `:names`.
//! A name in one and not the other is a compile error.

const std = @import("std");
const http = @import("http.zig");

/// What a handler gets: the request and an arena that dies with it.
pub const Context = struct {
    arena: std.mem.Allocator,
    request: http.Request,

    pub fn text(ctx: *Context, comptime fmt: []const u8, args: anytype) !http.Response {
        return .{ .body = try std.fmt.allocPrint(ctx.arena, fmt, args) };
    }

    pub fn json(ctx: *Context, value: anytype) !http.Response {
        return .{
            .content_type = "application/json",
            .body = try std.fmt.allocPrint(ctx.arena, "{f}", .{std.json.fmt(value, .{})}),
        };
    }

    /// Redirect to a path on this site. `//evil.com` and `/\evil.com` are
    /// refused, since browsers read them as another host (open redirect).
    // ponytail: local paths only; add `redirectAway(url)` when an app needs external redirects.
    pub fn redirect(_: *Context, to: []const u8) error{UnsafeRedirect}!http.Response {
        if (to.len == 0 or to[0] != '/') return error.UnsafeRedirect;
        // Browsers drop tabs and newlines and read `\` as `/`, so `/\t/evil.com`
        // would become `//evil.com`: refuse them anywhere, not just after the slash.
        for (to) |c| if (c <= 0x20 or c == 0x7f or c == '\\') return error.UnsafeRedirect;
        if (to.len > 1 and to[1] == '/') return error.UnsafeRedirect;
        return .{ .status = .see_other, .location = to };
    }
};

pub fn Router(comptime routes: anytype) type {
    inline for (routes) |r| checkRoute(r[1], r[2]);

    return struct {
        /// Run the first route that matches. No match is a 404; a path that
        /// matches with the wrong method is a 405.
        pub fn dispatch(ctx: *Context) !http.Response {
            var allowed: std.EnumSet(http.Method) = .empty;
            inline for (routes) |r| {
                if (try match(r[1], r[2], ctx)) |result| {
                    if (r[0] == ctx.request.method) return result.call();
                    allowed.insert(r[0]);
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

fn Params(comptime handler: anytype) type {
    const args = @typeInfo(@TypeOf(handler)).@"fn".param_types;
    return if (args.len == 2) args[1].? else void;
}

fn checkRoute(comptime pattern: []const u8, comptime handler: anytype) void {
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

        fn call(c: @This()) !http.Response {
            return if (Params(handler) == void) handler(c.ctx) else handler(c.ctx, c.params);
        }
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

// Tests

const testing = std.testing;

fn index(ctx: *Context) !http.Response {
    return ctx.text("index", .{});
}
fn showPost(ctx: *Context, p: struct { id: u64 }) !http.Response {
    return ctx.text("post {d}", .{p.id});
}
fn showUser(ctx: *Context, p: struct { name: []const u8, id: u32 }) !http.Response {
    return ctx.json(.{ .name = p.name, .id = p.id });
}

const App = Router(.{
    .{ .GET, "/", index },
    .{ .GET, "/posts/:id", showPost },
    .{ .GET, "/users/:name/:id", showUser },
});

fn get(method: http.Method, path: []const u8) !struct { http.Status, []const u8 } {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var ctx: Context = .{
        .arena = arena.allocator(),
        .request = .{ .method = method, .path = path, .query = "", .headers = &.{}, .content_length = 0 },
    };
    const res = try App.dispatch(&ctx);
    const body = try testing.allocator.dupe(u8, res.body);
    arena.deinit();
    return .{ res.status, body };
}

fn expectRoute(method: http.Method, path: []const u8, status: http.Status, body: []const u8) !void {
    const got = try get(method, path);
    defer testing.allocator.free(got[1]);
    try testing.expectEqual(status, got[0]);
    try testing.expectEqualStrings(body, got[1]);
}

test "dispatches with typed params" {
    try expectRoute(.GET, "/", .ok, "index");
    try expectRoute(.GET, "/posts/42", .ok, "post 42");
    try expectRoute(.GET, "/users/ada%20l/7", .ok, "{\"name\":\"ada l\",\"id\":7}");
}

test "bad params and unknown paths are 404, wrong method is 405" {
    try expectRoute(.GET, "/posts/abc", .not_found, "");
    try expectRoute(.GET, "/posts/-1", .not_found, "");
    try expectRoute(.GET, "/posts/99999999999999999999", .not_found, "");
    try expectRoute(.GET, "/posts/", .not_found, "");
    try expectRoute(.GET, "/posts/1/extra", .not_found, "");
    try expectRoute(.GET, "/nope", .not_found, "");
    try expectRoute(.GET, "/users/..%2Fetc/1", .not_found, "");
    try expectRoute(.GET, "/users/a%5Cb/1", .not_found, "");
    try expectRoute(.GET, "/users/%2E%2E/1", .not_found, "");
    try expectRoute(.GET, "/users/a%00/1", .not_found, "");
    try expectRoute(.GET, "/users/%FF/1", .not_found, "");
    try expectRoute(.POST, "/posts/1", .method_not_allowed, "");
}

const Multi = Router(.{
    .{ .GET, "/items/:id", showPost },
    .{ .DELETE, "/items/:id", showPost },
    .{ .PUT, "/items/:id", showPost },
});

test "405 lists every method the path allows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{
        .arena = arena.allocator(),
        .request = .{ .method = .POST, .path = "/items/1", .query = "", .headers = &.{}, .content_length = 0 },
    };
    const res = try Multi.dispatch(&ctx);
    try testing.expectEqual(http.Status.method_not_allowed, res.status);
    try testing.expectEqualStrings("GET, PUT, DELETE", res.allow.?);
}

test "redirect is local only" {
    var ctx: Context = undefined;
    try testing.expectEqualStrings("/posts/1", (try ctx.redirect("/posts/1")).location.?);
    for ([_][]const u8{ "", "https://evil.com", "//evil.com", "/\\evil.com", "/\t/evil.com", "/\n/evil.com", "/ /evil.com" }) |to|
        try testing.expectError(error.UnsafeRedirect, ctx.redirect(to));
}
