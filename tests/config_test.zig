const std = @import("std");
const zg = @import("zglobe");
const config = zg.config;
const FieldError = zg.schema.FieldError;

const testing = std.testing;

const Config = struct {
    port: u16 = 8080,
    host: []const u8 = "127.0.0.1",
    database_url: config.Secret,
    debug: bool = false,
    mode: enum { dev, prod } = .dev,
    workers: zg.Int(u8, .{ .min = 1, .max = 64 }) = .{ .value = 4 },
    sentry_dsn: ?zg.Url(.{}) = null,
};

fn envOf(pairs: []const [2][]const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(testing.allocator);
    errdefer env.deinit();
    for (pairs) |p| try env.put(p[0], p[1]);
    return env;
}

fn expectErrors(result: zg.schema.Result(Config), expected: []const FieldError) !void {
    const errors = switch (result) {
        .ok => return error.TestExpectedInvalid,
        .invalid => |e| e,
    };
    try testing.expectEqual(expected.len, errors.len);
    for (expected, errors) |want, got| {
        try testing.expectEqualStrings(want.field, got.field);
        try testing.expectEqualStrings(want.message, got.message);
    }
}

test "reads typed fields from the environment, with defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env = try envOf(&.{ .{ "PORT", "3000" }, .{ "DATABASE_URL", "postgres://u:hunter2@db/app" }, .{ "MODE", "prod" }, .{ "DEBUG", "1" } });
    defer env.deinit();

    const c = (try config.parse(Config, arena.allocator(), &env, "", "")).ok;
    try testing.expectEqual(3000, c.port);
    try testing.expectEqualStrings("127.0.0.1", c.host);
    try testing.expectEqualStrings("postgres://u:hunter2@db/app", c.database_url.value);
    try testing.expect(c.debug);
    try testing.expectEqual(.prod, c.mode);
    try testing.expectEqual(4, c.workers.value);
    try testing.expectEqual(null, c.sentry_dsn);
}

test "the environment wins over .env; a prefix is put in front of every name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env = try envOf(&.{.{ "APP_PORT", "9000" }});
    defer env.deinit();
    const file =
        \\# local settings
        \\export APP_PORT=1111
        \\APP_DATABASE_URL="postgres://local/app"   # quoted
        \\APP_HOST = 0.0.0.0 # trailing comment
        \\APP_WORKERS=2
        \\APP_WORKERS='8'
        \\
    ;
    const c = (try config.parse(Config, arena.allocator(), &env, file, "APP_")).ok;
    try testing.expectEqual(9000, c.port);
    try testing.expectEqualStrings("postgres://local/app", c.database_url.value);
    try testing.expectEqualStrings("0.0.0.0", c.host);
    try testing.expectEqual(8, c.workers.value); // the last line wins
}

test "every problem is reported by variable name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env = try envOf(&.{ .{ "PORT", "99999" }, .{ "MODE", "staging" }, .{ "DEBUG", "yes" } });
    defer env.deinit();
    try expectErrors(try config.parse(Config, arena.allocator(), &env, "", ""), &.{
        .{ .field = "PORT", .message = "has a value of the wrong type" },
        .{ .field = "DATABASE_URL", .message = "is required" },
        .{ .field = "DEBUG", .message = "has a value of the wrong type" },
        .{ .field = "MODE", .message = "has a value of the wrong type" },
    });

    // Rules too, named by variable.
    var env2 = try envOf(&.{ .{ "DATABASE_URL", "x" }, .{ "WORKERS", "0" }, .{ "SENTRY_DSN", "javascript:alert(1)" } });
    defer env2.deinit();
    try expectErrors(try config.parse(Config, arena.allocator(), &env2, "", ""), &.{
        .{ .field = "WORKERS", .message = "is too small" },
        .{ .field = "SENTRY_DSN", .message = "has a scheme that is not allowed" },
    });
}

test "a bad .env line is an error naming the line, not its text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env = try envOf(&.{});
    defer env.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "A=1\nnot a pair\n", ".env line 2" },
        .{ "=1\n", ".env line 1" },
        .{ "MY-KEY=1\n", ".env line 1" },
        .{ "A=\"unclosed\n", ".env line 1" },
        .{ "A='x' y\n", ".env line 1" },
    }) |case| try expectErrors(try config.parse(Config, arena.allocator(), &env, case[0], ""), &.{
        .{ .field = case[1], .message = "is not KEY=VALUE" },
    });
}

test "no value is ever printed: errors carry names, Secret prints redacted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secret = "hunter2-not-a-port";
    var env = try envOf(&.{ .{ "PORT", secret }, .{ "DATABASE_URL", secret } });
    defer env.deinit();

    const errors = (try config.parse(Config, a, &env, "", "")).invalid;
    for (errors) |e| {
        try testing.expect(std.mem.indexOf(u8, e.field, secret) == null);
        try testing.expect(std.mem.indexOf(u8, e.message, secret) == null);
    }
    const s: config.Secret = .{ .value = secret };
    try testing.expectEqualStrings("[redacted]", try std.fmt.allocPrint(a, "{f}", .{s}));
    try testing.expectEqualStrings("{\"key\":\"[redacted]\"}", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .key = s }, .{})}));
}

test "load reads the .env file, and a missing one is fine" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app.env", .data = "DATABASE_URL=postgres://file/app\nPORT=4000\n" });
    const path = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/app.env", .{tmp.sub_path});

    var env = try envOf(&.{});
    defer env.deinit();
    const c = try config.load(Config, arena.allocator(), testing.io, &env, .{ .dotenv = path });
    try testing.expectEqual(4000, c.port);
    try testing.expectEqualStrings("postgres://file/app", c.database_url.value);

    var with_url = try envOf(&.{.{ "DATABASE_URL", "x" }});
    defer with_url.deinit();
    const d = try config.load(Config, arena.allocator(), testing.io, &with_url, .{ .dotenv = "no-such-file.env" });
    try testing.expectEqual(8080, d.port);
}
