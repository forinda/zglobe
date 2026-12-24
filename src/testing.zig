//! Test an app in-process: requests go straight to its router, with no
//! socket, through the same error handling as the server.
//!
//!     var client: zg.testing.Client(App) = .init(std.testing.allocator, std.testing.io, .{});
//!     defer client.deinit();
//!     const res = try client.post("/notes", "{\"title\":\"Buy milk\"}");
//!     try std.testing.expectEqual(.created, res.status);
//!
//! Responses live until `deinit`. Run tests on `std.testing.allocator` so a
//! leak or a double free in the app fails the test.

const std = @import("std");
const http = @import("http.zig");
const router = @import("router.zig");

pub const Options = struct {
    /// The app state handlers get, as the server's `Options.state`.
    state: ?router.State = null,
};

pub fn Client(comptime App: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        io: std.Io,
        options: Options,

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) Self {
            return .{ .arena = .init(gpa), .io = io, .options = options };
        }

        pub fn deinit(c: *Self) void {
            c.arena.deinit();
        }

        pub const RequestOptions = struct {
            body: []const u8 = "",
            headers: []const http.Header = &.{},
        };

        /// Send a request to `target`, a path with an optional `?query`.
        /// A HEAD request gets no body back, as from the server.
        pub fn request(c: *Self, method: http.Method, target: []const u8, options: RequestOptions) !http.Response {
            const arena = c.arena.allocator();
            const q = std.mem.indexOfScalar(u8, target, '?');
            var ctx: router.Context = .{
                .arena = arena,
                .io = c.io,
                .app_state = c.options.state,
                .request = .{
                    .method = method,
                    .path = if (q) |i| target[0..i] else target,
                    .query = if (q) |i| target[i + 1 ..] else "",
                    .headers = try copyHeaders(arena, options.headers),
                    .content_length = options.body.len,
                    .keep_alive = true,
                    .body = try arena.dupe(u8, options.body),
                },
            };
            var res = try App.handle(&ctx);
            if (method == .HEAD or res.status == .no_content) res.body = "";
            return res;
        }

        pub fn get(c: *Self, target: []const u8) !http.Response {
            return c.request(.GET, target, .{});
        }

        pub fn delete(c: *Self, target: []const u8) !http.Response {
            return c.request(.DELETE, target, .{});
        }

        pub fn post(c: *Self, target: []const u8, body: []const u8) !http.Response {
            return c.request(.POST, target, .{ .body = body });
        }

        pub fn put(c: *Self, target: []const u8, body: []const u8) !http.Response {
            return c.request(.PUT, target, .{ .body = body });
        }

        pub fn patch(c: *Self, target: []const u8, body: []const u8) !http.Response {
            return c.request(.PATCH, target, .{ .body = body });
        }
    };
}

/// The headers and their bytes in `arena`, so a response that echoes one
/// (`X-Request-Id`, a CORS origin) stays valid after the caller's are gone.
fn copyHeaders(arena: std.mem.Allocator, headers: []const http.Header) ![]const http.Header {
    const out = try arena.alloc(http.Header, headers.len);
    for (out, headers) |*o, h| o.* = .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) };
    return out;
}
