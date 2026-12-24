//! Parse a query string into a schema struct, then validate it.

const std = @import("std");
const validate_ = @import("validate.zig");
const Result = @import("parse.zig").Result;
const FieldError = validate_.FieldError;

/// Parse `limit=10&after=2` into `T`, a struct whose fields are integers,
/// floats, bools, enums, strings, rule types (`Int`, `String`, `Email`...;
/// not `List`), or optionals of those. Keys and values are percent-decoded and `+` is a space.
///
/// A field without a default is required; an optional one defaults to null.
/// Unknown keys are ignored (cache busters, tracking). A key given twice is
/// an error, so two layers can never read different values. Each field gets
/// at most one error, so errors are bounded by the struct, not the input.
pub fn parseQuery(comptime T: type, arena: std.mem.Allocator, query: []const u8) error{OutOfMemory}!Result(T) {
    const info = @typeInfo(T).@"struct";
    const n = info.field_names.len;
    var value: T = undefined;
    var seen: [n]bool = @splat(false);
    var failed: [n]bool = @splat(false);
    var errors: std.ArrayList(FieldError) = .empty;

    var pairs = std.mem.tokenizeScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const key = try decode(arena, if (eq) |i| pair[0..i] else pair);
        inline for (info.field_names, info.field_types, 0..) |name, F, i| {
            if (!failed[i] and std.mem.eql(u8, key, name)) {
                const message: ?[]const u8 = if (seen[i]) "is given twice" else blk: {
                    seen[i] = true;
                    const text = try decode(arena, if (eq) |e| pair[e + 1 ..] else "");
                    @field(value, name) = parseValue(F, text) orelse break :blk "has a value of the wrong type";
                    break :blk null;
                };
                if (message) |m| {
                    failed[i] = true;
                    try errors.append(arena, .{ .field = name, .message = m });
                }
            }
        }
    }

    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, F, attrs, i| {
        if (!seen[i]) {
            if (attrs.defaultValue(F)) |default| {
                @field(value, name) = default;
            } else if (@typeInfo(F) == .optional) {
                @field(value, name) = null;
            } else {
                try errors.append(arena, .{ .field = name, .message = "is required" });
            }
        }
    }
    if (errors.items.len > 0) return .{ .invalid = errors.items };

    const broken = try validate_.validate(T, arena, value);
    return if (broken.len == 0) .{ .ok = value } else .{ .invalid = broken };
}

/// A query or config value, from its text: see `parseQuery` for the types.
pub fn parseValue(comptime F: type, text: []const u8) ?F {
    if (@typeInfo(F) == .@"struct" and @hasDecl(F, "parseText")) return F.parseText(text);
    if (@typeInfo(F) == .@"struct" and @hasDecl(F, "zg_rules"))
        return .{ .value = parseValue(@FieldType(F, "value"), text) orelse return null };
    return switch (@typeInfo(F)) {
        // Unwrapped explicitly: returned as is, a failed parse (null) would
        // coerce to a present value of null and read as "absent".
        .optional => |o| @as(F, parseValue(o.child, text) orelse return null),
        .int => if (text.len == 0) null else std.fmt.parseInt(F, text, 10) catch null,
        .float => if (text.len == 0) null else std.fmt.parseFloat(F, text) catch null,
        .bool => if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "1"))
            true
        else if (std.mem.eql(u8, text, "false") or std.mem.eql(u8, text, "0"))
            false
        else
            null,
        .@"enum" => std.meta.stringToEnum(F, text),
        .pointer => if (F == []const u8)
            (if (std.unicode.utf8ValidateSlice(text)) text else null)
        else
            @compileError("a query field is an integer, float, bool, enum, []const u8, a rule type or an optional of one"),
        else => @compileError("a query field is an integer, float, bool, enum, []const u8, a rule type or an optional of one"),
    };
}

/// Percent-decode, with `+` as a space. Text with neither is returned as is.
fn decode(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfAny(u8, s, "%+") == null) return s;
    const out = try arena.dupe(u8, s);
    std.mem.replaceScalar(u8, out, '+', ' ');
    return std.Uri.percentDecodeInPlace(out);
}
