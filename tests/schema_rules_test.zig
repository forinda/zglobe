//! The rule types beyond String and Int, and the contract for your own.

const std = @import("std");
const zg = @import("zglobe");
const schema = zg.schema;

const testing = std.testing;

/// The message `T` gives for `value`, or null when it passes.
fn checkOf(comptime T: type, value: @FieldType(T, "value")) ?[]const u8 {
    return (T{ .value = value }).check();
}

test "Email" {
    for ([_][]const u8{ "ada@example.com", "a.b+tag@mail.example.co.uk", "x_y-z@a-b.io", "o'neil@example.org" }) |ok|
        try testing.expectEqual(null, checkOf(zg.Email, ok));
    const long_local: [65]u8 = @splat('a');
    const long_label: [64]u8 = @splat('a');
    for ([_][]const u8{
        "",                            "ada",                         "@example.com",     "ada@",                "ada@localhost",
        "ada@@example.com",            "a@b@example.com",             ".ada@example.com", "ada.@example.com",    "a..b@example.com",
        "ada @example.com",            "ada@exa mple.com",            "ada@-example.com", "ada@example-.com",    "ada@example..com",
        "ada@example.com.",            "\"ada\"@example.com",         "ada@[127.0.0.1]",  "ada\r\n@example.com", "ada@ex\x00ample.com",
        "adá@example.com",
        &long_local ++ "@example.com", "a@" ++ &long_label ++ ".com",
    }) |bad| try testing.expectEqualStrings("is not an email address", checkOf(zg.Email, bad).?);
}

test "Url keeps out other schemes and malformed input" {
    const Web = zg.Url(.{});
    for ([_][]const u8{ "https://example.com", "http://example.com:8080/a?b=c#d", "HTTPS://EXAMPLE.COM/" }) |ok|
        try testing.expectEqual(null, checkOf(Web, ok));
    for ([_][]const u8{ "javascript:alert(1)", "data:text/html,x", "file:///etc/passwd", "ftp://example.com" }) |other|
        try testing.expectEqualStrings("has a scheme that is not allowed", checkOf(Web, other).?);
    for ([_][]const u8{
        "",                               "example.com",              "/relative",               "https://",                "https:///path",
        "https://exa mple.com",           "https://example.com/\r\n",
        "https://例え.jp",
        "https://example.com\\@evil.com", "https://ex\"ample.com",    "https://example.com/<x>", "https://example.com/{a}", "https://example.com/a|b",
        "https://example.com/^",          "https://exa_mple.com",     "https://-example.com",    "https://example..com",    "https://%65vil.com",
        "https://[zz::1]/",
    }) |bad| try testing.expectEqualStrings("is not a URL", checkOf(Web, bad).?);
    try testing.expectEqual(null, checkOf(Web, "http://127.0.0.1:8080/"));
    try testing.expectEqual(null, checkOf(Web, "http://[::1]:8080/a%20b"));

    // A user name before the host is how a link shows one host and goes to another.
    try testing.expectEqualStrings("has a user name, which is not allowed", checkOf(Web, "https://bank.com@evil.com/").?);
    try testing.expectEqualStrings("has a user name, which is not allowed", checkOf(Web, "https://u:p@example.com/").?);
    try testing.expectEqual(null, checkOf(zg.Url(.{ .userinfo = true }), "https://u:p@example.com/"));

    const Ftp = zg.Url(.{ .schemes = &.{"ftp"}, .max = 30 });
    try testing.expectEqual(null, checkOf(Ftp, "ftp://example.com"));
    try testing.expectEqualStrings("has a scheme that is not allowed", checkOf(Ftp, "https://example.com").?);
    try testing.expectEqualStrings("is too long", checkOf(Ftp, "ftp://example.com/aaaaaaaaaaaaaaaaaaa").?);
}

test "Uuid" {
    for ([_][]const u8{ "123e4567-e89b-12d3-a456-426614174000", "123E4567-E89B-12D3-A456-426614174000" }) |ok|
        try testing.expectEqual(null, checkOf(zg.Uuid, ok));
    for ([_][]const u8{ "", "123e4567e89b12d3a456426614174000", "123e4567-e89b-12d3-a456-42661417400", "123e4567-e89b-12d3-a456-4266141740000", "g23e4567-e89b-12d3-a456-426614174000", "123e4567_e89b-12d3-a456-426614174000", "{123e4567-e89b-12d3-a456-426614174000}" }) |bad|
        try testing.expectEqualStrings("is not a UUID", checkOf(zg.Uuid, bad).?);
}

test "Float refuses NaN and infinities whatever the bounds" {
    const Price = zg.Float(f64, .{ .min = 0, .max = 1000 });
    try testing.expectEqual(null, checkOf(Price, 9.99));
    try testing.expectEqualStrings("is too small", checkOf(Price, -0.01).?);
    try testing.expectEqualStrings("is too large", checkOf(Price, 1000.5).?);
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |v|
        try testing.expectEqualStrings("is not a finite number", checkOf(zg.Float(f64, .{}), v).?);
}

const Order = struct {
    sort: zg.Enum(enum { asc, desc }) = .{ .value = .asc },
    size: zg.OneOf(u16, &.{ 10, 25, 50 }) = .{ .value = 10 },
    view: zg.OneOf([]const u8, &.{ "list", "grid" }) = .{ .value = "list" },
    price: zg.Float(f32, .{ .min = 0 }) = .{ .value = 0 },
};

fn expectErrors(result: anytype, expected: []const schema.FieldError) !void {
    const errors = switch (result) {
        .ok => return error.TestExpectedInvalid,
        .invalid => |e| e,
    };
    try testing.expectEqual(expected.len, errors.len);
    for (expected, errors) |want, got| {
        try testing.expectEqualStrings(want.field, got.field);
        try testing.expectEqualStrings(want.message, got.message);
    }
}

test "Enum and OneOf name what is allowed, in JSON and in queries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = (try schema.parse(Order, a, "{\"sort\":\"desc\",\"size\":25,\"view\":\"grid\",\"price\":1.5}")).ok;
    try testing.expectEqual(.desc, ok.sort.value);
    try testing.expectEqual(25, ok.size.value);
    try testing.expectEqualStrings("grid", ok.view.value);
    try testing.expectEqualStrings("{\"sort\":\"desc\",\"size\":25,\"view\":\"grid\",\"price\":1.5}", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(ok, .{})}));

    const errors: []const schema.FieldError = &.{
        .{ .field = "sort", .message = "is not one of: asc, desc" },
        .{ .field = "size", .message = "is not one of: 10, 25, 50" },
        .{ .field = "view", .message = "is not one of: list, grid" },
    };
    try expectErrors(try schema.parse(Order, a, "{\"sort\":\"up\",\"size\":11,\"view\":\"table\"}"), errors);
    try expectErrors(try schema.parseQuery(Order, a, "sort=up&size=11&view=table"), errors);

    const q = (try schema.parseQuery(Order, a, "sort=desc&size=50&price=2.25")).ok;
    try testing.expectEqual(.desc, q.sort.value);
    try testing.expectEqual(2.25, q.price.value);
    try expectErrors(try schema.parseQuery(Order, a, "price=nan"), &.{.{ .field = "price", .message = "is not a finite number" }});
    try expectErrors(try schema.parseQuery(Order, a, "price=-1"), &.{.{ .field = "price", .message = "is too small" }});
    try expectErrors(try schema.parseQuery(Order, a, "price=abc"), &.{.{ .field = "price", .message = "has a value of the wrong type" }});
}

fn lowerWord(s: []const u8) ?[]const u8 {
    if (s.len == 0) return "is empty";
    for (s) |c| if (!std.ascii.isLower(c)) return "is not a lowercase word";
    return null;
}
const Tag = zg.Rule([]const u8, lowerWord);

const Post = struct {
    tags: zg.List(Tag, .{ .min = 1, .max = 3 }),
    contact: ?zg.Email = null,
};

test "List bounds its length and checks each item; a custom Rule plugs in" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = (try schema.parse(Post, a, "{\"tags\":[\"zig\",\"web\"],\"contact\":\"ada@example.com\"}")).ok;
    try testing.expectEqual(2, ok.tags.value.len);
    try testing.expectEqualStrings("web", ok.tags.value[1].value);
    try testing.expectEqualStrings("{\"tags\":[\"zig\",\"web\"],\"contact\":\"ada@example.com\"}", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(ok, .{})}));

    try expectErrors(try schema.parse(Post, a, "{\"tags\":[]}"), &.{.{ .field = "tags", .message = "has too few items" }});
    try expectErrors(try schema.parse(Post, a, "{\"tags\":[\"Zig\",\"\",\"ok\",\"x y\"],\"contact\":\"nope\"}"), &.{
        .{ .field = "tags", .message = "has too many items" },
        .{ .field = "tags[0]", .message = "is not a lowercase word" },
        .{ .field = "tags[1]", .message = "is empty" },
        .{ .field = "tags[3]", .message = "is not a lowercase word" },
        .{ .field = "contact", .message = "is not an email address" },
    });
    try expectErrors(try schema.parse(Post, a, "{\"tags\":\"zig\"}"), &.{.{ .field = "", .message = "has a value of the wrong type" }});
}

test "a List of many bad items stops at max_errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "{\"tags\":[");
    for (0..1000) |i| try json.appendSlice(a, if (i == 0) "\"X\"" else ",\"X\"");
    try json.appendSlice(a, "]}");
    const errors = (try schema.parse(struct { tags: zg.List(Tag, .{}) }, a, json.items)).invalid;
    try testing.expectEqual(schema.max_errors, errors.len);
}

const Member = struct {
    name: zg.String(.{ .min = 1 }),
    role: zg.Enum(enum { admin, viewer }),
};
fn notRoot(m: Member) ?[]const u8 {
    return if (std.mem.eql(u8, m.name.value, "root")) "may not be root" else null;
}

test "a Rule over a struct checks the rules inside it too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const T = struct { member: zg.Rule(Member, notRoot) };
    try expectErrors(try schema.parse(T, arena.allocator(), "{\"member\":{\"name\":\"\",\"role\":\"owner\"}}"), &.{
        .{ .field = "member.name", .message = "is too short" },
        .{ .field = "member.role", .message = "is not one of: admin, viewer" },
    });
    try expectErrors(try schema.parse(T, arena.allocator(), "{\"member\":{\"name\":\"root\",\"role\":\"admin\"}}"), &.{
        .{ .field = "member", .message = "may not be root" },
    });
    try testing.expect((try schema.parse(T, arena.allocator(), "{\"member\":{\"name\":\"ada\",\"role\":\"admin\"}}")) == .ok);
}
