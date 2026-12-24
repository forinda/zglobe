//! The per-request `Context` a handler gets.

const std = @import("std");
const http = @import("../http.zig");

/// App state shared by every request: a store, a pool, config. Set once on
/// the server with `State.of(&thing)`; handlers get it back with
/// `ctx.state(T)`, which checks the type instead of trusting a cast.
pub const State = struct {
    ptr: *anyopaque,
    tag: *const u8,

    pub fn of(ptr: anytype) State {
        const T = @typeInfo(@TypeOf(ptr)).pointer.child;
        return .{ .ptr = ptr, .tag = tagOf(T) };
    }
};

/// One address per type: a variable inside a struct made for `T` alone.
fn tagOf(comptime T: type) *const u8 {
    return &struct {
        const of_type = T;
        var tag: u8 = 0;
    }.tag;
}

/// What a handler gets: the request, an arena that dies with it, the `Io` to
/// wait on (locks, sleeps), and the app's shared state.
pub const Context = struct {
    arena: std.mem.Allocator,
    request: http.Request,
    io: std.Io,
    app_state: ?State = null,
    /// Set by the router before middleware runs: the incoming `X-Request-Id`
    /// if safe, else a random one. Put it in your log lines.
    request_id: []const u8 = "",

    /// The app state as a `*T`. `error.WrongState` if the server was given
    /// something else, `error.NoState` if it was given nothing.
    pub fn state(ctx: *const Context, comptime T: type) error{ NoState, WrongState }!*T {
        const s = ctx.app_state orelse return error.NoState;
        if (s.tag != tagOf(T)) return error.WrongState;
        return @ptrCast(@alignCast(s.ptr));
    }

    pub fn text(ctx: *Context, comptime fmt: []const u8, args: anytype) !http.Response {
        return .{ .body = try std.fmt.allocPrint(ctx.arena, fmt, args) };
    }

    pub fn json(ctx: *Context, value: anytype) !http.Response {
        return ctx.jsonStatus(.ok, value);
    }

    /// JSON with a status other than 200: `ctx.jsonStatus(.created, note)`.
    pub fn jsonStatus(ctx: *Context, status: http.Status, value: anytype) !http.Response {
        return .{
            .status = status,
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
