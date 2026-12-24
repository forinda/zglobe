const std = @import("std");
const zg = @import("zglobe");
const http = zg.http;
const Context = zg.Context;
const Router = zg.Router;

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
        .io = testing.io,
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
        .io = testing.io,
        .request = .{ .method = .POST, .path = "/items/1", .query = "", .headers = &.{}, .content_length = 0 },
    };
    const res = try Multi.dispatch(&ctx);
    try testing.expectEqual(http.Status.method_not_allowed, res.status);
    try testing.expectEqualStrings("GET, HEAD, PUT, DELETE", res.allow.?);
}

test "redirect is local only" {
    var ctx: Context = undefined;
    try testing.expectEqualStrings("/posts/1", (try ctx.redirect("/posts/1")).location.?);
    for ([_][]const u8{ "", "https://evil.com", "//evil.com", "/\\evil.com", "/\t/evil.com", "/\n/evil.com", "/ /evil.com" }) |to|
        try testing.expectError(error.UnsafeRedirect, ctx.redirect(to));
}

test "state comes back typed; a wrong or missing type is an error" {
    const Store = struct { count: u32 };
    const Other = struct { count: u32 };
    var store: Store = .{ .count = 7 };
    var ctx: Context = .{
        .arena = testing.allocator,
        .io = testing.io,
        .request = undefined,
        .app_state = .of(&store),
    };
    (try ctx.state(Store)).count += 1;
    try testing.expectEqual(8, store.count);
    try testing.expectError(error.WrongState, ctx.state(Other));
    ctx.app_state = null;
    try testing.expectError(error.NoState, ctx.state(Store));
}

test "health answers ok as JSON; jsonStatus sets the status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{ .arena = arena.allocator(), .io = testing.io, .request = undefined };
    const res = try zg.health(&ctx);
    try testing.expectEqual(http.Status.ok, res.status);
    try testing.expectEqualStrings("application/json", res.content_type);
    try testing.expectEqualStrings("{\"status\":\"ok\"}", res.body);
    try testing.expectEqual(http.Status.created, (try ctx.jsonStatus(.created, .{ .id = 1 })).status);
}
