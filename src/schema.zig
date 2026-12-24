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
/// structs, slices and arrays too. Fields are named by path: `author.name`,
/// `tags[2]`. A rule inside a union is a compile error, never skipped.
pub fn validate(comptime T: type, arena: std.mem.Allocator, value: T) error{OutOfMemory}![]const FieldError {
    var errors: std.ArrayList(FieldError) = .empty;
    try checkValue(T, arena, &errors, "", value);
    return errors.items;
}

fn checkValue(
    comptime T: type,
    arena: std.mem.Allocator,
    errors: *std.ArrayList(FieldError),
    path: []const u8,
    value: T,
) error{OutOfMemory}!void {
    if (comptime !hasRules(T)) return;
    switch (@typeInfo(T)) {
        .optional => |o| if (value) |v| try checkValue(o.child, arena, errors, path, v),
        .pointer => |p| switch (p.size) {
            .one => try checkValue(p.child, arena, errors, path, value.*),
            .slice => for (value, 0..) |item, i|
                try checkValue(p.child, arena, errors, try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i }), item),
            else => unreachable, // hasRules refuses these at compile time
        },
        .array => |a| for (value, 0..) |item, i|
            try checkValue(a.child, arena, errors, try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i }), item),
        .@"struct" => |s| if (@hasDecl(T, "zg_rules")) {
            if (value.check()) |message| try errors.append(arena, .{ .field = path, .message = message });
        } else if (comptime isJsonMap(T)) {
            var it = value.map.iterator();
            while (it.next()) |e| try checkValue(MapValue(T), arena, errors, try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, e.key_ptr.* }), e.value_ptr.*);
        } else inline for (s.field_names, s.field_types) |name, F| {
            const sub = if (path.len == 0) name else try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, name });
            try checkValue(F, arena, errors, sub, @field(value, name));
        },
        else => unreachable, // hasRules is false for every other type
    }
}

/// Whether a value of `T` can hold a rule anywhere inside it. Fails closed:
/// a rule somewhere `validate` cannot reach is a compile error, never skipped.
fn hasRules(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |o| hasRules(o.child),
        .pointer => |p| switch (p.size) {
            .one, .slice => hasRules(p.child),
            .many, .c => if (hasRules(p.child)) @compileError("schema rules behind a many-item pointer cannot be checked: " ++ @typeName(T)) else false,
        },
        .array => |a| hasRules(a.child),
        .@"struct" => |s| if (@hasDecl(T, "zg_rules")) true else if (isJsonMap(T)) hasRules(MapValue(T)) else for (s.field_types) |F| {
            if (hasRules(F)) break true;
        } else false,
        .@"union" => |u| for (u.field_types) |F| {
            if (hasRules(F)) @compileError("schema rules inside a union are not checked yet: " ++ @typeName(T));
        } else false,
        else => false,
    };
}

/// `std.json.ArrayHashMap(V)`: an object with arbitrary keys.
fn isJsonMap(comptime T: type) bool {
    return @hasField(T, "map") and @hasDecl(@FieldType(T, "map"), "values") and T == std.json.ArrayHashMap(MapValue(T));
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

test "writes back as plain JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v: NewPost = .{ .title = .{ .value = "Hello" }, .rating = .{ .value = 4 } };
    const out = try std.fmt.allocPrint(arena.allocator(), "{f}", .{std.json.fmt(v, .{})});
    try testing.expectEqualStrings("{\"title\":\"Hello\",\"rating\":4,\"published\":false}", out);
}
