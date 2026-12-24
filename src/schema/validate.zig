//! Walk a value and check every rule inside it. Fails closed: a rule the
//! walk cannot reach is a compile error, never skipped.

const std = @import("std");

pub const FieldError = struct {
    /// The field's name, or empty for an error about the whole input.
    field: []const u8,
    message: []const u8,
};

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
            // Rules inside the value too: a `List`'s items, a `Rule` over a struct.
            if (comptime @hasField(T, "value")) try checkValue(@FieldType(T, "value"), arena, errors, path, depth, value.value);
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
