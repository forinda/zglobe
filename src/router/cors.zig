//! CORS: which other sites' pages may call this API from a browser.
//!
//!     zg.group("", .{ .middleware = &.{zg.cors(.{ .origins = &.{"https://app.example.com"} })} }, .{ ... })
//!
//! Origins are an explicit list, compared exactly; `*` is refused. A
//! preflight (`OPTIONS` with `Access-Control-Request-Method`) is answered
//! here with a 204, before routing; the CORS headers are on it only for a
//! listed origin. Other answers get `Access-Control-Allow-Origin` for a
//! listed origin, and `Vary: Origin` always, so caches keep them apart.
//! Installed in nested groups, it adds its headers once.

const std = @import("std");
const http = @import("../http.zig");
const Context = @import("context.zig").Context;

pub const Options = struct {
    /// Exact origins, `scheme://host[:port]`: `https://app.example.com`.
    origins: []const []const u8,
    methods: []const u8 = "GET, HEAD, POST, PUT, PATCH, DELETE",
    headers: []const u8 = "Content-Type, Authorization",
    /// Seconds a browser may cache a preflight answer.
    max_age: u32 = 600,
    /// Send `Access-Control-Allow-Credentials: true` (cookies, auth headers).
    credentials: bool = false,
};

pub fn cors(comptime options: Options) type {
    if (options.origins.len == 0) @compileError("cors needs at least one origin");
    for (options.origins) |o| {
        if (std.mem.eql(u8, o, "*")) @compileError("cors takes an explicit list of origins, not *");
        if (!std.mem.startsWith(u8, o, "http://") and !std.mem.startsWith(u8, o, "https://"))
            @compileError("a cors origin is scheme://host[:port]: " ++ o);
        if (o[o.len - 1] == '/') @compileError("a cors origin has no path or trailing '/': " ++ o);
    }
    const max_age = std.fmt.comptimePrint("{d}", .{options.max_age});

    return struct {
        pub fn before(ctx: *Context) !?http.Response {
            if (ctx.request.method != .OPTIONS) return null;
            const origin = ctx.request.header("origin") orelse return null;
            if (ctx.request.header("access-control-request-method") == null) return null;

            var res: http.Response = .{ .status = .no_content };
            try res.addHeader(ctx.arena, "Vary", "Origin, Access-Control-Request-Method, Access-Control-Request-Headers");
            if (!allowed(origin)) return res;
            try res.addHeader(ctx.arena, "Access-Control-Allow-Origin", origin);
            try res.addHeader(ctx.arena, "Access-Control-Allow-Methods", options.methods);
            try res.addHeader(ctx.arena, "Access-Control-Allow-Headers", options.headers);
            try res.addHeader(ctx.arena, "Access-Control-Max-Age", max_age);
            if (options.credentials) try res.addHeader(ctx.arena, "Access-Control-Allow-Credentials", "true");
            return res;
        }

        pub fn after(ctx: *Context, res: *http.Response) !void {
            // Another CORS middleware (an outer group's) already answered:
            // a second Allow-Origin would make browsers refuse the response.
            if (res.header("Access-Control-Allow-Origin") != null) return;
            // Vary even without Origin, so a cache never hands a response
            // made for no origin (without Allow-Origin) to a listed one.
            try res.addHeader(ctx.arena, "Vary", "Origin");
            const origin = ctx.request.header("origin") orelse return;
            if (!allowed(origin)) return;
            try res.addHeader(ctx.arena, "Access-Control-Allow-Origin", origin);
            if (options.credentials) try res.addHeader(ctx.arena, "Access-Control-Allow-Credentials", "true");
        }

        fn allowed(origin: []const u8) bool {
            for (options.origins) |o| if (std.mem.eql(u8, o, origin)) return true;
            return false;
        }
    };
}
