//! Rule types: a field typed `String(.{ .min = 3 })` or
//! `Int(u8, .{ .max = 120 })` carries its rules and checks itself.
//!
//! The contract, for rule types of your own (see `Rule`): a struct with
//!
//! - a `value` field, what the handler reads;
//! - `pub const zg_rules`, any value: it marks the type as a rule type,
//!   so `validate` calls its `check`, then checks any rules inside `value`
//!   (a `List`'s items, a `Rule` over a struct with rule fields);
//! - `pub fn check(self) ?[]const u8`: null when the value passes, else a
//!   message that reads after the field's name ("is too short");
//! - `jsonParse` and `jsonStringify`, so the JSON is the bare value
//!   (`"ada"`, not `{"value":"ada"}`);
//! - optionally `pub fn parseText([]const u8) ?Self`, how a query string
//!   value becomes one. Without it, a query reads `value` as its own type.

const std = @import("std");

/// A rule type of your own: a `T` that passes when `checkFn` returns null.
///
///     fn lowerWord(s: []const u8) ?[]const u8 {
///         for (s) |c| if (!std.ascii.isLower(c)) return "is not a lowercase word";
///         return if (s.len == 0) "is empty" else null;
///     }
///     const Tag = zg.Rule([]const u8, lowerWord);
pub fn Rule(comptime T: type, comptime checkFn: fn (T) ?[]const u8) type {
    return Ruled(T, checkFn, checkFn);
}

/// A rule type over `T`; `rules` is what `zg_rules` holds.
pub fn Ruled(comptime T: type, comptime rules: anytype, comptime checkFn: fn (T) ?[]const u8) type {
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
            return checkFn(s.value);
        }
    };
}

pub const StringRules = struct {
    /// Length in Unicode code points, not bytes.
    min: usize = 0,
    max: usize = std.math.maxInt(usize),
};

pub fn String(comptime rules: StringRules) type {
    return Ruled([]const u8, rules, struct {
        fn check(v: []const u8) ?[]const u8 {
            const n = std.unicode.utf8CountCodepoints(v) catch return "is not valid UTF-8";
            if (n < rules.min) return "is too short";
            if (n > rules.max) return "is too long";
            return null;
        }
    }.check);
}

pub fn IntRules(comptime T: type) type {
    return struct {
        min: T = std.math.minInt(T),
        max: T = std.math.maxInt(T),
    };
}

pub fn Int(comptime T: type, comptime rules: IntRules(T)) type {
    return Ruled(T, rules, struct {
        fn check(v: T) ?[]const u8 {
            if (v < rules.min) return "is too small";
            if (v > rules.max) return "is too large";
            return null;
        }
    }.check);
}

pub fn FloatRules(comptime T: type) type {
    return struct {
        min: T = -std.math.floatMax(T),
        max: T = std.math.floatMax(T),
    };
}

/// A finite float: NaN and infinities are refused whatever the bounds.
pub fn Float(comptime T: type, comptime rules: FloatRules(T)) type {
    return Ruled(T, rules, struct {
        fn check(v: T) ?[]const u8 {
            if (!std.math.isFinite(v)) return "is not a finite number";
            if (v < rules.min) return "is too small";
            if (v > rules.max) return "is too large";
            return null;
        }
    }.check);
}
