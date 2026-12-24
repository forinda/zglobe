const std = @import("std");
const zg = @import("zglobe");
const http = zg.http;

const testing = std.testing;

const Counter = struct { hits: u32 = 0 };

fn hit(ctx: *zg.Context) !zg.Response {
    const c = try ctx.state(Counter);
    c.hits += 1;
    return ctx.json(.{ .hits = c.hits, .query = ctx.request.query, .agent = ctx.request.header("user-agent") });
}
fn echo(ctx: *zg.Context) !zg.Response {
    return ctx.text("{s} {s}", .{ @tagName(ctx.request.method), ctx.request.body });
}
fn fail(_: *zg.Context) !zg.Response {
    return error.Boom;
}
fn gone(_: *zg.Context) !zg.Response {
    return .{ .status = .no_content, .body = "ignored" };
}

const App = zg.Router(.{
    .{ .GET, "/hit", hit },
    .{ .POST, "/echo", echo },
    .{ .PUT, "/echo", echo },
    .{ .PATCH, "/echo", echo },
    .{ .GET, "/fail", fail },
    .{ .DELETE, "/gone", gone },
});

test "requests reach handlers with state, query, headers and body" {
    var counter: Counter = .{};
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{ .state = .of(&counter) });
    defer client.deinit();

    const res = try client.request(.GET, "/hit?a=1&b=2", .{ .headers = &.{.{ .name = "User-Agent", .value = "test" }} });
    try testing.expectEqual(http.Status.ok, res.status);
    try testing.expectEqualStrings("{\"hits\":1,\"query\":\"a=1&b=2\",\"agent\":\"test\"}", res.body);
    _ = try client.get("/hit");
    try testing.expectEqual(2, counter.hits);

    try testing.expectEqualStrings("POST x", (try client.post("/echo", "x")).body);
    try testing.expectEqualStrings("PUT y", (try client.put("/echo", "y")).body);
    try testing.expectEqualStrings("PATCH z", (try client.patch("/echo", "z")).body);
}

test "responses outlive the caller's header bytes" {
    var counter: Counter = .{};
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{ .state = .of(&counter) });
    defer client.deinit();

    var id = "abc".*;
    const res = try client.request(.GET, "/hit", .{ .headers = &.{.{ .name = "X-Request-Id", .value = &id }} });
    id = "xyz".*;
    try testing.expectEqualStrings("abc", res.header("X-Request-Id").?);
}

test "errors are 500, HEAD and 204 have no body, as from the server" {
    var counter: Counter = .{};
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{ .state = .of(&counter) });
    defer client.deinit();

    testing.log_level = .err; // the 500 logs a warning on purpose; the runner resets it per test
    try testing.expectEqual(http.Status.internal_server_error, (try client.get("/fail")).status);

    const head = try client.request(.HEAD, "/hit", .{});
    try testing.expectEqual(http.Status.ok, head.status);
    try testing.expectEqualStrings("", head.body);

    const res = try client.delete("/gone");
    try testing.expectEqual(http.Status.no_content, res.status);
    try testing.expectEqualStrings("", res.body);
    try testing.expectEqual(http.Status.not_found, (try client.get("/nope")).status);
}
