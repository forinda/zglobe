//! Groups: routes under one path prefix sharing middleware.
//!
//!     zg.Router(.{
//!         .{ .GET, "/health", zg.health },
//!         zg.group("/admin", .{ .middleware = &.{Auth} }, .{
//!             .{ .GET, "/", dashboard },      // GET /admin
//!             .{ .GET, "/users/:id", user },  // GET /admin/users/:id
//!         }),
//!     })
//!
//! Groups nest; an inner group's middleware runs after the outer's. For
//! middleware on the whole app, wrap every route in `zg.group("", ...)`.

const std = @import("std");
const middleware = @import("middleware.zig");

pub const Options = struct {
    middleware: []const type = &.{},
};

pub fn group(comptime prefix: []const u8, comptime options: Options, comptime routes: anytype) type {
    if (prefix.len > 0 and (prefix[0] != '/' or prefix[prefix.len - 1] == '/'))
        @compileError("a group prefix is \"\" or starts with '/' and does not end with one: " ++ prefix);
    for (options.middleware) |M| middleware.check(M);
    return struct {
        pub const zg_prefix = prefix;
        pub const zg_middleware = options.middleware;
        pub const zg_routes = routes;
    };
}

/// One route with its full pattern and the middleware around it.
pub fn Route(comptime m: anytype, comptime p: []const u8, comptime h: anytype, comptime c: []const type) type {
    return struct {
        pub const method = m;
        pub const pattern = p;
        pub const handler = h;
        pub const chain = c;
    };
}

/// Every route in `entries`, groups opened, in order.
pub fn flatten(comptime prefix: []const u8, comptime chain: []const type, comptime entries: anytype) []const type {
    comptime {
        var out: []const type = &.{};
        for (entries) |e| {
            if (@TypeOf(e) == type and @hasDecl(e, "zg_routes")) {
                out = out ++ flatten(prefix ++ e.zg_prefix, chain ++ e.zg_middleware, e.zg_routes);
            } else {
                const pattern = if (prefix.len > 0 and std.mem.eql(u8, e[1], "/")) prefix else prefix ++ e[1];
                out = out ++ &[_]type{Route(e[0], pattern, e[2], chain)};
            }
        }
        return out;
    }
}
