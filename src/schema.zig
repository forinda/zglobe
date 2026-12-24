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

/// Check every rule on an already-built value.
pub fn validate(comptime T: type, arena: std.mem.Allocator, value: T) error{OutOfMemory}![]const FieldError {
    var errors: std.ArrayList(FieldError) = .empty;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (comptime @typeInfo(F) == .@"struct" and @hasDecl(F, "zg_rules")) {
            if (@field(value, name).check()) |message|
                try errors.append(arena, .{ .field = name, .message = message });
        }
    }
    return errors.items;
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

test "writes back as plain JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v: NewPost = .{ .title = .{ .value = "Hello" }, .rating = .{ .value = 4 } };
    const out = try std.fmt.allocPrint(arena.allocator(), "{f}", .{std.json.fmt(v, .{})});
    try testing.expectEqualStrings("{\"title\":\"Hello\",\"rating\":4,\"published\":false}", out);
}
