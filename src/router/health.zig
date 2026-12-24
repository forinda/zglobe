//! A health check handler, routed like any other:
//! `.{ .GET, "/health", zg.health }`.

const http = @import("../http.zig");
const Context = @import("context.zig").Context;

/// Answers 200 `{"status":"ok"}` while the server is accepting requests.
pub fn health(ctx: *Context) !http.Response {
    return ctx.json(.{ .status = "ok" });
}
