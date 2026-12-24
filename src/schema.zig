//! Schemas are plain structs. A field typed `String(.{ .min = 3 })` or
//! `Int(u8, .{ .max = 120 })` carries its rules; any other field type is
//! checked by its type alone. `parse` reads JSON into the struct and checks
//! every rule, returning the value or a list of field errors.

const std = @import("std");

pub const StringRules = struct {
    /// Length in Unicode code points, not bytes.
    min: usize = 0,
    max: usize = std.math.maxInt(usize),
};

pub fn String(comptime rules: StringRules) type {
    return struct {
        value: []const u8,

        pub const zg_rules = rules;
        const Self = @This();

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            return .{ .value = try std.json.innerParse([]const u8, a, source, options) };
        }

        pub fn jsonStringify(s: Self, w: anytype) !void {
            try w.write(s.value);
        }

        fn check(s: Self) ?[]const u8 {
            const n = std.unicode.utf8CountCodepoints(s.value) catch return "is not valid UTF-8";
            if (n < rules.min) return "is too short";
            if (n > rules.max) return "is too long";
            return null;
        }
    };
}

pub fn IntRules(comptime T: type) type {
    return struct {
        min: T = std.math.minInt(T),
        max: T = std.math.maxInt(T),
    };
}

pub fn Int(comptime T: type, comptime rules: IntRules(T)) type {
    return struct {
        value: T,

        pub const zg_rules = rules;
        const Self = @This();

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            return .{ .value = try std.json.innerParse(T, a, source, options) };
        }

        pub fn jsonStringify(s: Self, w: anytype) !void {
            try w.write(s.value);
        }

        fn check(s: Self) ?[]const u8 {
            if (s.value < rules.min) return "is too small";
            if (s.value > rules.max) return "is too large";
            return null;
        }
    };
}

pub const FieldError = struct {
    /// The field's name, or empty for an error about the whole input.
    field: []const u8,
    message: []const u8,
};

pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        invalid: []const FieldError,
    };
}

/// Parse JSON into `T` and check every rule. Strings in the result point
/// into `arena` or `bytes`. Unknown fields are an error.
pub fn parse(comptime T: type, arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Result(T) {
    // std.json parses recursively: refuse deep nesting before it can exhaust the stack.
    if (try tooDeep(arena, bytes))
        return .{ .invalid = try arena.dupe(FieldError, &.{.{ .field = "", .message = "is nested too deeply" }}) };
    const value = std.json.parseFromSliceLeaky(T, arena, bytes, .{}) catch |err| {
        const message: []const u8 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MissingField => "a required field is missing",
            error.UnknownField => "has an unknown field",
            error.DuplicateField => "has a field twice",
            error.UnexpectedToken, error.InvalidNumber, error.Overflow, error.InvalidCharacter, error.InvalidEnumTag => "has a value of the wrong type",
            else => "is not valid JSON",
        };
        return .{ .invalid = try arena.dupe(FieldError, &.{.{ .field = "", .message = message }}) };
    };
    const errors = try validate(T, arena, value);
    return if (errors.len == 0) .{ .ok = value } else .{ .invalid = errors };
}

/// Check every rule on an already-built value, inside optionals, nested
/// structs, slices, arrays and JSON maps too. Fields are named by path:
/// `author.name`, `tags[2]`, `labels.fr`. A rule `validate` cannot reach is a
/// compile error, never skipped.
///
/// Memory stays bounded by the input: paths live on the stack and become a
/// string only when a rule fails, long map keys are cut to `max_key_len` in
/// paths, and checking stops after `max_errors` errors.
pub fn validate(comptime T: type, arena: std.mem.Allocator, value: T) error{OutOfMemory}![]const FieldError {
    var errors: std.ArrayList(FieldError) = .empty;
    try checkValue(T, arena, &errors, &.{ .parent = null, .segment = .root }, 0, value);
    return errors.items;
}

pub const max_errors = 100;
/// Deepest nesting of JSON objects and arrays, and of values `validate` walks.
pub const max_depth = 64;

/// Whether `bytes` nests objects or arrays deeper than `max_depth`. Malformed
/// JSON answers false: the real parse reports it.
fn tooDeep(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    var scanner = std.json.Scanner.initCompleteInput(arena, bytes);
    defer scanner.deinit();
    var depth: usize = 0;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        switch (token) {
            .object_begin, .array_begin => {
                depth += 1;
                if (depth > max_depth) return true;
            },
            .object_end, .array_end => depth -= 1,
            .end_of_document => return false,
            else => {},
        }
    }
}
pub const max_key_len = 64;

/// One step of a field path, linked to its parent on the stack.
const Path = struct {
    parent: ?*const Path,
    segment: union(enum) { root, field: []const u8, index: usize, key: []const u8 },

    fn render(p: *const Path, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var steps: std.ArrayList(*const Path) = .empty;
        var at: ?*const Path = p;
        while (at) |step| : (at = step.parent) try steps.append(arena, step);

        var out: std.ArrayList(u8) = .empty;
        var i = steps.items.len;
        while (i > 0) {
            i -= 1;
            switch (steps.items[i].segment) {
                .root => {},
                .field => |name| {
                    if (out.items.len > 0) try out.append(arena, '.');
                    try out.appendSlice(arena, name);
                },
                .index => |n| try out.print(arena, "[{d}]", .{n}),
                .key => |key| {
                    if (out.items.len > 0) try out.append(arena, '.');
                    try out.appendSlice(arena, key[0..@min(key.len, max_key_len)]);
                    if (key.len > max_key_len) try out.appendSlice(arena, "...");
                },
            }
        }
        return out.items;
    }
};

fn checkValue(
    comptime T: type,
    arena: std.mem.Allocator,
    errors: *std.ArrayList(FieldError),
    path: *const Path,
    depth: usize,
    value: T,
) error{OutOfMemory}!void {
    if (comptime !hasRules(T)) return;
    if (errors.items.len >= max_errors) return;
    if (depth > max_depth and comptime !@hasDecl(Leaf(T), "zg_rules")) {
        try errors.append(arena, .{ .field = try path.render(arena), .message = "is nested too deeply" });
        return;
    }
    const d = depth + 1;
    switch (@typeInfo(T)) {
        .optional => |o| if (value) |v| try checkValue(o.child, arena, errors, path, depth, v),
        .pointer => |p| switch (p.size) {
            .one => try checkValue(p.child, arena, errors, path, depth, value.*),
            .slice => for (value, 0..) |item, i|
                try checkValue(p.child, arena, errors, &.{ .parent = path, .segment = .{ .index = i } }, d, item),
            else => unreachable, // hasRules refuses these at compile time
        },
        .array => |a| for (value, 0..) |item, i|
            try checkValue(a.child, arena, errors, &.{ .parent = path, .segment = .{ .index = i } }, d, item),
        .@"struct" => |s| if (@hasDecl(T, "zg_rules")) {
            if (value.check()) |message|
                try errors.append(arena, .{ .field = try path.render(arena), .message = message });
        } else if (comptime isJsonMap(T)) {
            var it = value.map.iterator();
            while (it.next()) |e|
                try checkValue(MapValue(T), arena, errors, &.{ .parent = path, .segment = .{ .key = e.key_ptr.* } }, d, e.value_ptr.*);
        } else inline for (s.field_names, s.field_types) |name, F| {
            try checkValue(F, arena, errors, &.{ .parent = path, .segment = .{ .field = name } }, d, @field(value, name));
        },
        else => unreachable, // hasRules is false for every other type
    }
}

/// `T` with optionals and single pointers taken off: what `checkValue` will
/// actually look at. Rule types are leaves, so the depth limit skips them.
fn Leaf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| Leaf(o.child),
        .pointer => |p| if (p.size == .one) Leaf(p.child) else struct {},
        .@"struct" => T,
        else => struct {},
    };
}

/// Whether a value of `T` can hold a rule anywhere inside it. Fails closed:
/// a rule somewhere `validate` cannot reach is a compile error, never skipped.
fn hasRules(comptime T: type) bool {
    return hasRulesIn(T, &.{});
}

/// `seen` holds the types on the current walk, so recursive types end. A
/// type met again on its own walk answers false: its other fields are
/// already being searched from where it was first entered, so no rule is lost.
fn hasRulesIn(comptime T: type, comptime seen: []const type) bool {
    for (seen) |S| if (S == T) return false;
    const next = seen ++ .{T};
    return switch (@typeInfo(T)) {
        .optional => |o| hasRulesIn(o.child, next),
        .pointer => |p| switch (p.size) {
            .one, .slice => hasRulesIn(p.child, next),
            .many, .c => if (hasRulesIn(p.child, next)) @compileError("schema rules behind a many-item pointer cannot be checked: " ++ @typeName(T)) else false,
        },
        .array => |a| hasRulesIn(a.child, next),
        .@"struct" => |s| if (@hasDecl(T, "zg_rules")) true else if (isJsonMap(T)) hasRulesIn(MapValue(T), next) else for (s.field_types) |F| {
            if (hasRulesIn(F, next)) break true;
        } else false,
        .@"union" => |u| for (u.field_types) |F| {
            if (hasRulesIn(F, next)) @compileError("schema rules inside a union are not checked yet: " ++ @typeName(T));
        } else false,
        else => false,
    };
}

/// `std.json.ArrayHashMap(V)`: an object with arbitrary keys.
fn isJsonMap(comptime T: type) bool {
    if (!@hasField(T, "map")) return false;
    const M = @FieldType(T, "map");
    if (@typeInfo(M) != .@"struct" or !@hasDecl(M, "values")) return false;
    if (@typeInfo(@TypeOf(M.values)) != .@"fn") return false;
    return T == std.json.ArrayHashMap(MapValue(T));
}

fn MapValue(comptime T: type) type {
    return @typeInfo(@typeInfo(@TypeOf(@FieldType(T, "map").values)).@"fn".return_type.?).pointer.child;
}

// Tests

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
