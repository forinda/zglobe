//! Request ids: every request gets one, echoed as `X-Request-Id` and put
//! in the router's log lines.

const std = @import("std");
const Context = @import("context.zig").Context;

/// The longest incoming id that is kept.
pub const max_len = 64;

/// The incoming `X-Request-Id` if it is safe to echo and log (1 to 64 of
/// `A-Z a-z 0-9 - _ .`), otherwise 16 random bytes as hex.
pub fn of(ctx: *Context) error{OutOfMemory}![]const u8 {
    if (ctx.request.header("x-request-id")) |id| if (isSafe(id)) return id;
    var raw: [16]u8 = undefined;
    ctx.io.random(&raw);
    return std.fmt.allocPrint(ctx.arena, "{x}", .{&raw});
}

fn isSafe(id: []const u8) bool {
    if (id.len == 0 or id.len > max_len) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}
