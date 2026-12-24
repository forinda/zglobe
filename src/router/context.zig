//! The per-request `Context` a handler gets.

const std = @import("std");
const http = @import("../http.zig");

/// What a handler gets: the request and an arena that dies with it.
pub const Context = struct {
    arena: std.mem.Allocator,
    request: http.Request,

    pub fn text(ctx: *Context, comptime fmt: []const u8, args: anytype) !http.Response {
        return .{ .body = try std.fmt.allocPrint(ctx.arena, fmt, args) };
    }

    pub fn json(ctx: *Context, value: anytype) !http.Response {
        return .{
            .content_type = "application/json",
            .body = try std.fmt.allocPrint(ctx.arena, "{f}", .{std.json.fmt(value, .{})}),
        };
    }

    /// Redirect to a path on this site. `//evil.com` and `/\evil.com` are
    /// refused, since browsers read them as another host (open redirect).
    // ponytail: local paths only; add `redirectAway(url)` when an app needs external redirects.
    pub fn redirect(_: *Context, to: []const u8) error{UnsafeRedirect}!http.Response {
        if (to.len == 0 or to[0] != '/') return error.UnsafeRedirect;
        // Browsers drop tabs and newlines and read `\` as `/`, so `/\t/evil.com`
        // would become `//evil.com`: refuse them anywhere, not just after the slash.
        for (to) |c| if (c <= 0x20 or c == 0x7f or c == '\\') return error.UnsafeRedirect;
        if (to.len > 1 and to[1] == '/') return error.UnsafeRedirect;
        return .{ .status = .see_other, .location = to };
    }
};
