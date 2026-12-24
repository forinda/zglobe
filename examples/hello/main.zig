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

const NewNote = struct {
    title: zg.String(.{ .min = 1, .max = 80 }),
    pinned: bool = false,
};

/// The body is parsed and every rule checked before the note is used.
fn createNote(ctx: *zg.Context) !zg.Response {
    switch (try zg.schema.parse(NewNote, ctx.arena, ctx.request.body)) {
        .ok => |note| {
            var res = try ctx.json(note);
            res.status = .created;
            return res;
        },
        .invalid => |errors| {
            var res = try ctx.json(.{ .errors = errors });
            res.status = .unprocessable_entity;
            return res;
        },
    }
}

const App = zg.Router(.{
    .{ .GET, "/", index },
    .{ .GET, "/hello/:name", hello },
    .{ .GET, "/add/:a/:b", add },
    .{ .POST, "/notes", createNote },
});

pub fn main(init: std.process.Init) !void {
    const port_text = init.environ_map.get("PORT") orelse "8080";
    const port = std.fmt.parseInt(u16, port_text, 10) catch {
        std.log.err("PORT must be a number from 0 to 65535, got '{s}'", .{port_text});
        return error.BadPort;
    };

    var server: zg.Server(App) = try .init(init.gpa, init.io, .{
        .address = try .parse("127.0.0.1", port),
    });
    defer server.deinit();

    std.log.info("listening on http://127.0.0.1:{d}", .{server.port()});
    try server.run();
}
