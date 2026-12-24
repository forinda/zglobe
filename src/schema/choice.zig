//! Rule types for a fixed set of values: `Enum(E)` and `OneOf(T, values)`.
//! Unlike a plain enum field, a value outside the set is an error on its
//! field that lists what is allowed, not a parse error for the whole input.

const std = @import("std");
const rules = @import("rules.zig");

/// One of `E`'s tags, by name: `"asc"` for `.asc`.
pub fn Enum(comptime E: type) type {
    const names = std.meta.fieldNames(E);
    const message = comptime blk: {
        var m: []const u8 = "is not one of:";
        for (names, 0..) |n, i| m = m ++ (if (i == 0) " " else ", ") ++ n;
        break :blk m;
    };
    return struct {
        value: E,
        /// Set when the input named no tag, for `check` to report. `value`
        /// is then meaningless, and a handler never sees it: the request is
        /// answered with the error first.
        unknown: bool = false,

        pub const zg_rules = E;
        const Self = @This();

        pub fn parseText(text: []const u8) ?Self {
            const v = std.meta.stringToEnum(E, text) orelse return .{ .value = @field(E, names[0]), .unknown = true };
            return .{ .value = v };
        }

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            return parseText(try std.json.innerParse([]const u8, a, source, options)).?;
        }

        pub fn jsonStringify(s: Self, w: anytype) !void {
            try w.write(@tagName(s.value));
        }

        pub fn check(s: Self) ?[]const u8 {
            return if (s.unknown) message else null;
        }
    };
}

/// A `T`, a string or integer, equal to one of `values`:
/// `OneOf([]const u8, &.{ "asc", "desc" })`, `OneOf(u16, &.{ 256, 512 })`.
pub fn OneOf(comptime T: type, comptime values: []const T) type {
    if (values.len == 0) @compileError("OneOf needs at least one value");
    const message = comptime blk: {
        var m: []const u8 = "is not one of:";
        for (values, 0..) |v, i| m = m ++ (if (i == 0) " " else ", ") ++
            (if (T == []const u8) v else std.fmt.comptimePrint("{d}", .{v}));
        break :blk m;
    };
    return rules.Ruled(T, values, struct {
        fn check(v: T) ?[]const u8 {
            for (values) |allowed| {
                if (if (T == []const u8) std.mem.eql(u8, v, allowed) else v == allowed) return null;
            }
            return message;
        }
    }.check);
}
