//! Rule types: a field typed `String(.{ .min = 3 })` or
//! `Int(u8, .{ .max = 120 })` carries its rules and checks itself.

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

        /// The first broken rule, as a message, or null when the value passes.
        pub fn check(s: Self) ?[]const u8 {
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

        /// The first broken rule, as a message, or null when the value passes.
        pub fn check(s: Self) ?[]const u8 {
            if (s.value < rules.min) return "is too small";
            if (s.value > rules.max) return "is too large";
            return null;
        }
    };
}
