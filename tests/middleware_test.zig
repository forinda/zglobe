//! Groups, middleware, error answers and request ids.

const std = @import("std");
const zg = @import("zglobe");
const http = zg.http;
const Context = zg.Context;

const testing = std.testing;

/// What ran, in order: one letter per step.
var trace_buf: [64]u8 = undefined;
var trace: std.ArrayList(u8) = .initBuffer(&trace_buf);

fn step(c: u8) void {
    trace.appendBounded(c) catch @panic("trace is full");
}

/// Outer: `a` before, `A` after.
const Outer = struct {
    pub fn before(_: *Context) !?http.Response {
        step('a');
        return null;
    }
    pub fn after(_: *Context, _: *http.Response) !void {
        step('A');
    }
};

/// Inner: `b` before, `B` after; answers 401 early without `Authorization`.
const Auth = struct {
    pub fn before(ctx: *Context) !?http.Response {
        step('b');
        if (ctx.request.header("authorization") == null) return try zg.router.problem(ctx, .unauthorized, null);
        return null;
    }
    pub fn after(_: *Context, _: *http.Response) !void {
        step('B');
    }
};

/// After only: tags every response it sees.
const Tag = struct {
    pub fn after(ctx: *Context, res: *http.Response) !void {
        try res.addHeader(ctx.arena, "X-Tag", "yes");
    }
};

fn open_(ctx: *Context) !http.Response {
    step('h');
    return ctx.text("open", .{});
}
fn dashboard(ctx: *Context) !http.Response {
    step('h');
    return ctx.text("dashboard", .{});
}
fn user(ctx: *Context, p: struct { id: u32 }) !http.Response {
    step('h');
    return ctx.text("user {d}", .{p.id});
}
fn missing(_: *Context) !http.Response {
    step('h');
    return error.NotFound;
}
fn boom(_: *Context) !http.Response {
    return error.Boom;
}
fn whoami(ctx: *Context) !http.Response {
    return ctx.text("{s}", .{ctx.request_id});
}

const App = zg.Router(.{
    zg.group("", .{ .middleware = &.{ Outer, Tag } }, .{
        .{ .GET, "/", open_ },
        .{ .GET, "/missing", missing },
        .{ .GET, "/boom", boom },
        .{ .GET, "/whoami", whoami },
        zg.group("/admin", .{ .middleware = &.{Auth} }, .{
            .{ .GET, "/", dashboard },
            .{ .GET, "/users/:id", user },
        }),
    }),
});

fn expectTrace(want: []const u8) !void {
    defer trace.clearRetainingCapacity();
    try testing.expectEqualStrings(want, trace.items);
}

test "befores run outer first, afters in reverse, around the handler" {
    defer trace.clearRetainingCapacity();
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    const auth: []const http.Header = &.{.{ .name = "Authorization", .value = "x" }};
    try testing.expectEqualStrings("dashboard", (try client.request(.GET, "/admin", .{ .headers = auth })).body);
    try expectTrace("abhBA");
    const res = try client.request(.GET, "/admin/users/7", .{ .headers = auth });
    try testing.expectEqualStrings("user 7", res.body);
    try testing.expectEqualStrings("yes", header(res, "X-Tag").?);
    try expectTrace("abhBA");

    // Outside the inner group, only the outer middleware runs.
    try testing.expectEqualStrings("open", (try client.get("/")).body);
    try expectTrace("ahA");
}

test "a before that answers stops the request; outer afters still run" {
    defer trace.clearRetainingCapacity();
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    const res = try client.get("/admin/users/7");
    try testing.expectEqual(http.Status.unauthorized, res.status);
    try testing.expectEqualStrings("application/problem+json", res.content_type);
    try testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Unauthorized\",\"status\":401}", res.body);
    try testing.expectEqualStrings("yes", header(res, "X-Tag").?);
    try expectTrace("abA"); // no handler, no B
}

test "handler errors map to problem answers that afters see" {
    defer trace.clearRetainingCapacity();
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    const res = try client.get("/missing");
    try testing.expectEqual(http.Status.not_found, res.status);
    try testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Not Found\",\"status\":404}", res.body);
    try testing.expectEqualStrings("yes", header(res, "X-Tag").?);
    try expectTrace("ahA");

    // An unlisted error is a 500 that names nothing to the client.
    testing.log_level = .err; // it logs a warning on purpose
    const fail = try client.get("/boom");
    try testing.expectEqual(http.Status.internal_server_error, fail.status);
    try testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Internal Server Error\",\"status\":500}", fail.body);
    try testing.expect(std.mem.indexOf(u8, fail.body, "Boom") == null);
    try expectTrace("aA");

    try testing.expectEqual(http.Status.not_found, zg.router.statusOf(error.NotFound).?);
    try testing.expectEqual(http.Status.conflict, zg.router.statusOf(error.Conflict).?);
    try testing.expectEqual(null, zg.router.statusOf(error.Boom));
}

test "404s run the middleware every route shares; 405s the matching route's" {
    defer trace.clearRetainingCapacity();
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    const nope = try client.get("/nope");
    try testing.expectEqual(http.Status.not_found, nope.status);
    try testing.expectEqualStrings("yes", header(nope, "X-Tag").?);
    try expectTrace("aA");

    // The group's Auth runs before the 405 is answered.
    try testing.expectEqual(http.Status.unauthorized, (try client.post("/admin", "")).status);
    try expectTrace("abA");
    const auth: []const http.Header = &.{.{ .name = "Authorization", .value = "x" }};
    const wrong = try client.request(.POST, "/admin", .{ .headers = auth });
    try testing.expectEqual(http.Status.method_not_allowed, wrong.status);
    try testing.expectEqualStrings("GET, HEAD", wrong.allow.?);
    try expectTrace("abBA");
}

test "every answer has a request id: a safe incoming one or a new one" {
    defer trace.clearRetainingCapacity();
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    const kept = try client.request(.GET, "/whoami", .{ .headers = &.{.{ .name = "X-Request-Id", .value = "req-1.A_b" }} });
    try testing.expectEqualStrings("req-1.A_b", kept.body);
    try testing.expectEqualStrings("req-1.A_b", header(kept, "X-Request-Id").?);

    const long: []const u8 = &@as([65]u8, @splat('a'));
    for ([_][]const u8{ "", "has space", "a\"b", "<script>", long }) |bad| {
        const res = try client.request(.GET, "/whoami", .{ .headers = &.{.{ .name = "X-Request-Id", .value = bad }} });
        try testing.expectEqual(32, res.body.len);
        try testing.expectEqualStrings(res.body, header(res, "X-Request-Id").?);
    }

    const a = try client.get("/whoami");
    const b = try client.get("/whoami");
    try testing.expect(!std.mem.eql(u8, a.body, b.body));
    try testing.expectEqual(32, header(try client.get("/nope"), "X-Request-Id").?.len);
    trace.clearRetainingCapacity();
}

fn header(res: http.Response, name: []const u8) ?[]const u8 {
    for (res.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}
