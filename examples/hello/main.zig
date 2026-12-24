//! The smallest Z Globe app: a few routes and a server.
//!
//!     zig build hello                 # listens on http://127.0.0.1:8080
//!     PORT=3000 zig build hello
//!
//!     curl localhost:8080/
//!     curl localhost:8080/hello/ada
//!     curl localhost:8080/add/2/40
//!     curl -d '{"title":"Buy milk"}' localhost:8080/notes
//!     curl -d '{"title":""}' localhost:8080/notes      # 422 with field errors
//!     curl -d '{"title":"x","tags":["zig","Web"],"color":"red"}' localhost:8080/notes
//!                                                  # 422: tags[1] and color

const std = @import("std");
const zg = @import("zglobe");

fn index(ctx: *zg.Context) !zg.Response {
    return ctx.text("Hello from Z Globe\n", .{});
}

/// `:name` arrives decoded and checked: no `/`, `..` or control bytes.
fn hello(ctx: *zg.Context, p: struct { name: []const u8 }) !zg.Response {
    return ctx.text("Hello, {s}!\n", .{p.name});
}

/// `/add/abc/1` is a 404 before this runs. Overflow is a 400, not a crash.
fn add(ctx: *zg.Context, p: struct { a: i64, b: i64 }) !zg.Response {
    const sum = std.math.add(i64, p.a, p.b) catch
        return .{ .status = .bad_request, .body = "the sum does not fit in 64 bits\n" };
    return ctx.json(.{ .a = p.a, .b = p.b, .sum = sum });
}

/// A rule of your own: a function from the value to an error message, or
/// null when it passes. `zg.Rule` makes it a field type like `zg.String`.
fn lowercaseWord(s: []const u8) ?[]const u8 {
    if (s.len == 0 or s.len > 20) return "is not 1 to 20 letters";
    for (s) |c| if (!std.ascii.isLower(c)) return "is not a lowercase word";
    return null;
}
const Tag = zg.Rule([]const u8, lowercaseWord);

const NewNote = struct {
    title: zg.String(.{ .min = 1, .max = 80 }),
    pinned: bool = false,
    /// Up to 5 tags, each checked by `lowercaseWord`.
    tags: zg.List(Tag, .{ .max = 5 }) = .{ .value = &.{} },
    color: zg.Enum(enum { yellow, blue, green }) = .{ .value = .yellow },
};

/// The body is parsed and every rule checked before this runs: a bad one
/// is a 422 with every field error.
fn createNote(ctx: *zg.Context, note: zg.Body(NewNote)) !zg.Response {
    return ctx.jsonStatus(.created, note.value);
}

const App = zg.Router(.{
    .{ .GET, "/", index },
    .{ .GET, "/hello/:name", hello },
    .{ .GET, "/add/:a/:b", add },
    .{ .POST, "/notes", createNote },
});

/// Read at startup by `zg.config.load`: `PORT=3000` or a `.env` line.
const Config = struct {
    port: u16 = 8080,
};

pub fn main(init: std.process.Init) !void {
    // From the environment or `.env`; a bad PORT stops here with a clear error.
    const config = try zg.config.load(Config, init.arena.allocator(), init.io, init.environ_map, .{});

    var server: zg.Server(App) = try .init(init.gpa, init.io, .{
        .address = try .parse("127.0.0.1", config.port),
    });
    defer server.deinit();

    std.log.info("listening on http://127.0.0.1:{d}", .{server.port()});
    try server.run();
}

test "a custom rule checks each tag" {
    var client: zg.testing.Client(App) = .init(std.testing.allocator, std.testing.io, .{});
    defer client.deinit();

    const ok = try client.post("/notes", "{\"title\":\"x\",\"tags\":[\"zig\"]}");
    try std.testing.expectEqualStrings("{\"title\":\"x\",\"pinned\":false,\"tags\":[\"zig\"],\"color\":\"yellow\"}", ok.body);

    const bad = try client.post("/notes", "{\"title\":\"x\",\"tags\":[\"zig\",\"Web\"],\"color\":\"red\"}");
    try std.testing.expectEqualStrings(
        "{\"type\":\"about:blank\",\"title\":\"Unprocessable Entity\",\"status\":422,\"errors\":[" ++
            "{\"field\":\"tags[1]\",\"message\":\"is not a lowercase word\"}," ++
            "{\"field\":\"color\",\"message\":\"is not one of: yellow, blue, green\"}]}",
        bad.body,
    );
}
