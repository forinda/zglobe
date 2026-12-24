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

const not_found = "{\"type\":\"about:blank\",\"title\":\"Not Found\",\"status\":404}";
const not_allowed = "{\"type\":\"about:blank\",\"title\":\"Method Not Allowed\",\"status\":405}";

fn expectRoute(method: http.Method, path: []const u8, status: http.Status, body: []const u8) !void {
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();
    const res = try client.request(method, path, .{});
    try testing.expectEqual(status, res.status);
    try testing.expectEqualStrings(body, res.body);
}

test "dispatches with typed params" {
    try expectRoute(.GET, "/", .ok, "index");
    try expectRoute(.GET, "/posts/42", .ok, "post 42");
    try expectRoute(.GET, "/users/ada%20l/7", .ok, "{\"name\":\"ada l\",\"id\":7}");
}

test "bad params and unknown paths are 404, wrong method is 405" {
    try expectRoute(.GET, "/posts/abc", .not_found, not_found);
    try expectRoute(.GET, "/posts/-1", .not_found, not_found);
    try expectRoute(.GET, "/posts/99999999999999999999", .not_found, not_found);
    try expectRoute(.GET, "/posts/", .not_found, not_found);
    try expectRoute(.GET, "/posts/1/extra", .not_found, not_found);
    try expectRoute(.GET, "/nope", .not_found, not_found);
    try expectRoute(.GET, "/users/..%2Fetc/1", .not_found, not_found);
    try expectRoute(.GET, "/users/a%5Cb/1", .not_found, not_found);
    try expectRoute(.GET, "/users/%2E%2E/1", .not_found, not_found);
    try expectRoute(.GET, "/users/a%00/1", .not_found, not_found);
    try expectRoute(.GET, "/users/%FF/1", .not_found, not_found);
    try expectRoute(.POST, "/posts/1", .method_not_allowed, not_allowed);
}

const Multi = Router(.{
    .{ .GET, "/items/:id", showPost },
    .{ .DELETE, "/items/:id", showPost },
    .{ .PUT, "/items/:id", showPost },
});

test "405 lists every method the path allows" {
    var client: zg.testing.Client(Multi) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();
    const res = try client.post("/items/1", "");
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

const Input = struct { title: zg.String(.{ .min = 1 }) };
const Page = struct { limit: zg.Int(u8, .{ .max = 50 }) = .{ .value = 10 } };

fn save(ctx: *Context, p: struct { id: u64 }, body: zg.Body(Input), query: zg.Query(Page)) !http.Response {
    return ctx.text("{d} {s} {d}", .{ p.id, body.value.title.value, query.value.limit.value });
}
/// Extractors in any order, without path params.
fn search(ctx: *Context, query: zg.Query(Page), body: zg.Body(Input)) !http.Response {
    return ctx.text("{s} {d}", .{ body.value.title.value, query.value.limit.value });
}

const Typed = Router(.{
    .{ .POST, "/items/:id", save },
    .{ .POST, "/search", search },
});

test "Body and Query arrive parsed and checked" {
    var client: zg.testing.Client(Typed) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    try testing.expectEqualStrings("7 hat 10", (try client.post("/items/7", "{\"title\":\"hat\"}")).body);
    try testing.expectEqualStrings("7 hat 3", (try client.post("/items/7?limit=3", "{\"title\":\"hat\"}")).body);
    try testing.expectEqualStrings("hat 5", (try client.post("/search?limit=5", "{\"title\":\"hat\"}")).body);
}

test "a bad body is 422 and a bad query 400, before the handler runs" {
    var client: zg.testing.Client(Typed) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    const body = try client.post("/items/7", "{\"title\":\"\"}");
    try testing.expectEqual(http.Status.unprocessable_entity, body.status);
    try testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Unprocessable Entity\",\"status\":422,\"errors\":[{\"field\":\"title\",\"message\":\"is too short\"}]}", body.body);
    try testing.expectEqual(http.Status.unprocessable_entity, (try client.post("/items/7", "")).status);

    const query = try client.post("/items/7?limit=99", "{\"title\":\"hat\"}");
    try testing.expectEqual(http.Status.bad_request, query.status);
    try testing.expectEqualStrings("{\"type\":\"about:blank\",\"title\":\"Bad Request\",\"status\":400,\"errors\":[{\"field\":\"limit\",\"message\":\"is too large\"}]}", query.body);

    // The path is matched first: a bad id is still a 404.
    try testing.expectEqual(http.Status.not_found, (try client.post("/items/x", "{\"title\":\"hat\"}")).status);
}
