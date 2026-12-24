//! Middleware: a type with `before`, `after` or both.
//!
//!     const Auth = struct {
//!         /// Return a response to answer early; null lets the request through.
//!         pub fn before(ctx: *zg.Context) !?zg.Response { ... }
//!         /// Change the response on the way out.
//!         pub fn after(ctx: *zg.Context, res: *zg.Response) !void { ... }
//!     };
//!
//! Befores run in the order listed, outer groups first; afters run in the
//! reverse order. A middleware's `after` runs only when its `before` let
//! the request through, so one that answers early sees no `after` of its
//! own, while the outer ones still run theirs. Afters also see the answer
//! to an error from the handler or an inner middleware (see `problem.zig`).

const std = @import("std");
const http = @import("../http.zig");
const Context = @import("context.zig").Context;
const problem = @import("problem.zig");

pub fn check(comptime M: type) void {
    if (@typeInfo(M) != .@"struct" or !(@hasDecl(M, "before") or @hasDecl(M, "after")))
        @compileError("middleware " ++ @typeName(M) ++ " needs a pub fn before or after");
}

/// Run `chain` around `inner.run(ctx)`.
pub fn run(comptime chain: []const type, ctx: *Context, inner: anytype) !http.Response {
    if (chain.len == 0) return inner.run(ctx);
    const M = chain[0];
    if (@hasDecl(M, "before")) if (try M.before(ctx)) |early| return early;
    // An inner middleware's error is answered here, so this after (CORS,
    // say) is on that answer too.
    var res = run(chain[1..], ctx, inner) catch |err| try problem.fromError(ctx, err);
    if (@hasDecl(M, "after")) try M.after(ctx, &res);
    return res;
}

/// The middleware every chain starts with: what a 404 runs.
pub fn common(comptime chains: []const []const type) []const type {
    if (chains.len == 0) return &.{};
    var n = chains[0].len;
    for (chains[1..]) |c| {
        n = @min(n, c.len);
        for (c[0..n], 0..) |M, i| if (M != chains[0][i]) {
            n = i;
            break;
        };
    }
    return chains[0][0..n];
}
