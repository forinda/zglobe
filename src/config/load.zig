//! Typed config: one struct, read from the environment and `.env`, checked
//! at startup.
//!
//!     const Config = struct {
//!         port: u16 = 8080,
//!         database_url: zg.config.Secret,
//!         log_level: enum { debug, info, warn } = .info,
//!         workers: zg.Int(u8, .{ .min = 1 }) = .{ .value = 4 },
//!     };
//!     const config = try zg.config.load(Config, arena, io, init.environ_map, .{});
//!
//! A field `database_url` is read from `DATABASE_URL` (with `prefix` in
//! front, if set). The environment wins over `.env`; a missing `.env` is
//! fine. Field types are those a query takes (integers, floats, bools,
//! enums, strings, rule types, optionals) and `Secret`. A field without a
//! default is required. Every problem is reported at once, by variable
//! name, and no value is ever printed: a typo in a secret does not land in
//! the logs.

const std = @import("std");
const schema = @import("../schema.zig");
const dotenv = @import("dotenv.zig");

const log = std.log.scoped(.zglobe);

pub const Options = struct {
    /// Put in front of every variable name: `APP_` reads `APP_PORT`.
    prefix: []const u8 = "",
    /// The `.env` file to read, relative to the working directory; null
    /// for none.
    dotenv: ?[]const u8 = ".env",
    /// The largest `.env` read.
    max_dotenv: usize = 1024 * 1024,
};

/// A value that prints as `[redacted]`, with `{f}` or as JSON. Read it
/// with `.value`.
pub const Secret = struct {
    value: []const u8,

    pub fn parseText(text: []const u8) ?Secret {
        return .{ .value = text };
    }

    pub fn format(_: Secret, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("[redacted]");
    }

    pub fn jsonStringify(_: Secret, w: anytype) !void {
        try w.write("[redacted]");
    }
};

pub const Error = error{ InvalidConfig, OutOfMemory } || std.Io.Dir.ReadFileAllocError;

/// Read `T` from `env` and the `.env` file. On a problem, log each one by
/// variable name, never by value, and return `error.InvalidConfig`.
/// Strings in the result live in `arena` or `env`.
pub fn load(comptime T: type, arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, options: Options) Error!T {
    const text: []const u8 = if (options.dotenv) |path|
        std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(options.max_dotenv)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => |e| return e,
        }
    else
        "";
    switch (try parse(T, arena, env, text, options.prefix)) {
        .ok => |config| return config,
        .invalid => |errors| {
            for (errors) |e| log.err("config: {s} {s}", .{ e.field, e.message });
            return error.InvalidConfig;
        },
    }
}

/// `load` without the file and the logging: `dotenv` is the file's text.
/// Errors name variables (`DATABASE_URL`) or `.env` lines.
pub fn parse(comptime T: type, arena: std.mem.Allocator, env: *const std.process.Environ.Map, dotenv_text: []const u8, prefix: []const u8) error{OutOfMemory}!schema.Result(T) {
    const file = switch (try dotenv.parse(arena, dotenv_text)) {
        .ok => |entries| entries,
        .bad_line => |n| return .{ .invalid = try arena.dupe(schema.FieldError, &.{.{
            .field = try std.fmt.allocPrint(arena, ".env line {d}", .{n}),
            .message = "is not KEY=VALUE",
        }}) },
    };

    const info = @typeInfo(T).@"struct";
    var value: T = undefined;
    var errors: std.ArrayList(schema.FieldError) = .empty;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        const var_name = try envName(arena, prefix, name);
        const text = env.get(var_name) orelse lookup(file, var_name);
        if (text) |t| {
            if (schema.parseText(F, t)) |v| {
                @field(value, name) = v;
            } else try errors.append(arena, .{ .field = var_name, .message = "has a value of the wrong type" });
        } else if (attrs.defaultValue(F)) |default| {
            @field(value, name) = default;
        } else if (@typeInfo(F) == .optional) {
            @field(value, name) = null;
        } else try errors.append(arena, .{ .field = var_name, .message = "is required" });
    }
    if (errors.items.len > 0) return .{ .invalid = errors.items };

    const broken = try schema.validate(T, arena, value);
    if (broken.len == 0) return .{ .ok = value };
    // Rules name struct fields; name the variable instead.
    const renamed = try arena.dupe(schema.FieldError, broken);
    for (renamed) |*e| e.field = try envName(arena, prefix, e.field);
    return .{ .invalid = renamed };
}

/// The last entry wins, as when a shell sources the file.
fn lookup(entries: []const dotenv.Entry, key: []const u8) ?[]const u8 {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, entries[i].key, key)) return entries[i].value;
    }
    return null;
}

fn envName(arena: std.mem.Allocator, prefix: []const u8, field: []const u8) error{OutOfMemory}![]const u8 {
    const out = try std.mem.concat(arena, u8, &.{ prefix, field });
    for (out[prefix.len..]) |*c| c.* = std.ascii.toUpper(c.*);
    return out;
}
