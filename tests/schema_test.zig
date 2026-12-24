const std = @import("std");
const zg = @import("zglobe");
const schema = zg.schema;
const String = schema.String;
const Int = schema.Int;
const FieldError = schema.FieldError;
const parse = schema.parse;
const validate = schema.validate;
const max_errors = schema.max_errors;
const max_depth = schema.max_depth;
const max_key_len = schema.max_key_len;

const testing = std.testing;

const NewPost = struct {
    title: String(.{ .min = 3, .max = 10 }),
    rating: Int(u8, .{ .min = 1, .max = 5 }),
    published: bool = false,
};

fn expectInvalid(json: []const u8, expected: []const FieldError) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parse(NewPost, arena.allocator(), json);
    try testing.expect(r == .invalid);
    try testing.expectEqual(expected.len, r.invalid.len);
    for (expected, r.invalid) |e, got| {
        try testing.expectEqualStrings(e.field, got.field);
        try testing.expectEqualStrings(e.message, got.message);
    }
}

test "parses and checks a valid value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parse(NewPost, arena.allocator(), "{\"title\":\"Héllo\",\"rating\":5}");
    try testing.expectEqualStrings("Héllo", r.ok.title.value);
    try testing.expectEqual(5, r.ok.rating.value);
    try testing.expect(!r.ok.published);
}

test "reports every broken rule by field" {
    try expectInvalid("{\"title\":\"Hi\",\"rating\":9}", &.{
        .{ .field = "title", .message = "is too short" },
        .{ .field = "rating", .message = "is too large" },
    });
    try expectInvalid("{\"title\":\"\\u00e9\\u00e9\\u00e9\\u00e9\\u00e9\\u00e9\\u00e9\\u00e9\\u00e9\\u00e9x\",\"rating\":1}", &.{
        .{ .field = "title", .message = "is too long" },
    });
}

test "bad input is an error, never a crash" {
    try expectInvalid("{\"title\":\"Hello\"}", &.{.{ .field = "", .message = "a required field is missing" }});
    try expectInvalid("{\"title\":\"Hello\",\"rating\":1,\"admin\":true}", &.{.{ .field = "", .message = "has an unknown field" }});
    try expectInvalid("{\"title\":\"Hello\",\"rating\":300}", &.{.{ .field = "", .message = "has a value of the wrong type" }});
    try expectInvalid("{\"title\":", &.{.{ .field = "", .message = "is not valid JSON" }});
}

test "checks rules in optionals, nested structs and slices" {
    const Author = struct { name: String(.{ .min = 2 }) };
    const Doc = struct {
        subtitle: ?String(.{ .max = 3 }) = null,
        author: Author,
        tags: []const String(.{ .min = 1 }) = &.{},
        ids: []const u64 = &.{},
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parse(Doc, arena.allocator(),
        \\{"subtitle":"toolong","author":{"name":"A"},"tags":["ok",""],"ids":[1,2]}
    );
    const expected = [_]FieldError{
        .{ .field = "subtitle", .message = "is too long" },
        .{ .field = "author.name", .message = "is too short" },
        .{ .field = "tags[1]", .message = "is too short" },
    };
    try testing.expectEqual(expected.len, r.invalid.len);
    for (expected, r.invalid) |e, got| {
        try testing.expectEqualStrings(e.field, got.field);
        try testing.expectEqualStrings(e.message, got.message);
    }
}

test "checks rules behind single pointers and in maps" {
    const Name = String(.{ .min = 2 });
    const Doc = struct {
        owner: *const Name,
        editor: ?*const Name = null,
        labels: std.json.ArrayHashMap(Name) = .{},
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parse(Doc, arena.allocator(),
        \\{"owner":"A","editor":"B","labels":{"en":"ok","fr":"x"}}
    );
    const expected = [_]FieldError{
        .{ .field = "owner", .message = "is too short" },
        .{ .field = "editor", .message = "is too short" },
        .{ .field = "labels.fr", .message = "is too short" },
    };
    try testing.expectEqual(expected.len, r.invalid.len);
    for (expected, r.invalid) |e, got| {
        try testing.expectEqualStrings(e.field, got.field);
        try testing.expectEqualStrings(e.message, got.message);
    }
}

test "error paths stay small: long keys cut, errors capped" {
    const Doc = struct { labels: std.json.ArrayHashMap([]const String(.{ .min = 1 })) = .{} };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "{\"labels\":{\"");
    try json.appendNTimes(a, 'k', 10_000);
    try json.appendSlice(a, "\":[");
    for (0..1000) |i| try json.appendSlice(a, if (i == 0) "\"\"" else ",\"\"");
    try json.appendSlice(a, "]}}");

    const r = try parse(Doc, a, json.items);
    try testing.expectEqual(max_errors, r.invalid.len);
    const first = r.invalid[0].field;
    try testing.expectEqual("labels.".len + max_key_len + "...[0]".len, first.len);
    try testing.expect(std.mem.endsWith(u8, first, "...[0]"));
}

test "recursive types, json.Value and plain fields named map" {
    const Node = struct {
        name: String(.{ .min = 1 }),
        children: []const @This() = &.{},
    };
    const Doc = struct { map: u32, extra: std.json.Value = .null, tree: Node };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parse(Doc, arena.allocator(),
        \\{"map":1,"extra":{"any":[1]},"tree":{"name":"a","children":[{"name":"b"},{"name":""}]}}
    );
    try testing.expectEqual(1, r.invalid.len);
    try testing.expectEqualStrings("tree.children[1].name", r.invalid[0].field);
}

test "deep nesting is refused, not a stack overflow" {
    const Node = struct {
        name: String(.{ .min = 1 }),
        children: []const @This() = &.{},
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var json: std.ArrayList(u8) = .empty;
    for (0..100_000) |_| try json.appendSlice(a, "{\"name\":\"a\",\"children\":[");
    for (0..100_000) |_| try json.appendSlice(a, "]}");
    const r = try parse(Node, a, json.items);
    try testing.expectEqualStrings("is nested too deeply", r.invalid[0].message);

    // validate bounds a value built in code too.
    var leaf: Node = .{ .name = .{ .value = "x" } };
    var nodes: [max_depth + 2]Node = undefined;
    var below: []const Node = (&leaf)[0..1];
    for (&nodes) |*n| {
        n.* = .{ .name = .{ .value = "x" }, .children = below };
        below = n[0..1];
    }
    const errors = try validate(Node, a, below[0]);
    try testing.expectEqual(1, errors.len);
    try testing.expectEqualStrings("is nested too deeply", errors[0].message);
}

test "writes back as plain JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v: NewPost = .{ .title = .{ .value = "Hello" }, .rating = .{ .value = 4 } };
    const out = try std.fmt.allocPrint(arena.allocator(), "{f}", .{std.json.fmt(v, .{})});
    try testing.expectEqualStrings("{\"title\":\"Hello\",\"rating\":4,\"published\":false}", out);
}
