//! Parse JSON into a schema struct, then validate it.

const std = @import("std");
const validate_ = @import("validate.zig");
const FieldError = validate_.FieldError;
const validate = validate_.validate;
const max_depth = validate_.max_depth;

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
