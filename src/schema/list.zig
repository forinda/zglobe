//! `List(T, .{ .min, .max })`: a slice with bounds on its length. The
//! items' own rules are checked too, each named by its index (`tags[2]`).

const std = @import("std");

pub const ListRules = struct {
    min: usize = 0,
    max: usize = std.math.maxInt(usize),
};

pub fn List(comptime T: type, comptime rules: ListRules) type {
    return struct {
        value: []const T,

        pub const zg_rules = rules;
        const Self = @This();

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            return .{ .value = try std.json.innerParse([]const T, a, source, options) };
        }

        pub fn jsonStringify(s: Self, w: anytype) !void {
            try w.write(s.value);
        }

        pub fn check(s: Self) ?[]const u8 {
            if (s.value.len < rules.min) return "has too few items";
            if (s.value.len > rules.max) return "has too many items";
            return null;
        }
    };
}
