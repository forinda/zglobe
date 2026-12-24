const std = @import("std");
const zg = @import("zglobe");
const http = zg.http;
const Context = zg.Context;

const testing = std.testing;

fn list(ctx: *Context) !http.Response {
    return ctx.text("notes", .{});
}
fn missing(_: *Context) !http.Response {
    return error.NotFound;
}

const Cors = zg.cors(.{ .origins = &.{ "https://app.example.com", "http://localhost:5173" }, .credentials = true });

const App = zg.Router(.{
    zg.group("/api", .{ .middleware = &.{Cors} }, .{
        .{ .GET, "/notes", list },
        .{ .POST, "/notes", list },
        .{ .GET, "/missing", missing },
    }),
});

fn header(res: http.Response, name: []const u8) ?[]const u8 {
    for (res.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

fn preflight(client: anytype, origin: []const u8) !http.Response {
    return client.request(.OPTIONS, "/api/notes", .{ .headers = &.{
        .{ .name = "Origin", .value = origin },
        .{ .name = "Access-Control-Request-Method", .value = "POST" },
    } });
}

test "a preflight from a listed origin is answered with the allow headers" {
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    const res = try preflight(&client, "https://app.example.com");
    try testing.expectEqual(http.Status.no_content, res.status);
    try testing.expectEqualStrings("https://app.example.com", header(res, "Access-Control-Allow-Origin").?);
    try testing.expectEqualStrings("GET, HEAD, POST, PUT, PATCH, DELETE", header(res, "Access-Control-Allow-Methods").?);
    try testing.expectEqualStrings("Content-Type, Authorization", header(res, "Access-Control-Allow-Headers").?);
    try testing.expectEqualStrings("600", header(res, "Access-Control-Max-Age").?);
    try testing.expectEqualStrings("true", header(res, "Access-Control-Allow-Credentials").?);
    try testing.expect(header(res, "Vary") != null);
}

test "an unlisted origin gets no CORS headers" {
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();

    // Close to a listed one, but not equal: compared exactly.
    for ([_][]const u8{ "https://evil.com", "https://app.example.com.evil.com", "http://app.example.com", "null" }) |origin| {
        const pre = try preflight(&client, origin);
        try testing.expectEqual(http.Status.no_content, pre.status);
        try testing.expectEqual(null, header(pre, "Access-Control-Allow-Origin"));
        try testing.expectEqual(null, header(pre, "Access-Control-Allow-Methods"));

        const res = try client.request(.GET, "/api/notes", .{ .headers = &.{.{ .name = "Origin", .value = origin }} });
        try testing.expectEqualStrings("notes", res.body);
        try testing.expectEqual(null, header(res, "Access-Control-Allow-Origin"));
        try testing.expectEqualStrings("Origin", header(res, "Vary").?);
    }
}

test "answers to a listed origin carry Allow-Origin, errors included" {
    var client: zg.testing.Client(App) = .init(testing.allocator, testing.io, .{});
    defer client.deinit();
    const from: []const http.Header = &.{.{ .name = "Origin", .value = "http://localhost:5173" }};

    const res = try client.request(.GET, "/api/notes", .{ .headers = from });
    try testing.expectEqualStrings("http://localhost:5173", header(res, "Access-Control-Allow-Origin").?);
    try testing.expectEqualStrings("Origin", header(res, "Vary").?);

    const err = try client.request(.GET, "/api/missing", .{ .headers = from });
    try testing.expectEqual(http.Status.not_found, err.status);
    try testing.expectEqualStrings("http://localhost:5173", header(err, "Access-Control-Allow-Origin").?);

    // Not a preflight: OPTIONS without Access-Control-Request-Method is routed (405).
    const plain = try client.request(.OPTIONS, "/api/notes", .{ .headers = from });
    try testing.expectEqual(http.Status.method_not_allowed, plain.status);

    // No Origin: no CORS headers at all.
    const same = try client.get("/api/notes");
    try testing.expectEqual(null, header(same, "Vary"));
}
