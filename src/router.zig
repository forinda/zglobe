//! Routing: a compile-time route table and the per-request context. See
//! `router/table.zig` and `router/context.zig`.

pub const Context = @import("router/context.zig").Context;
pub const State = @import("router/context.zig").State;
pub const health = @import("router/health.zig").health;
pub const Router = @import("router/table.zig").Router;
pub const Body = @import("router/extract.zig").Body;
pub const Query = @import("router/extract.zig").Query;
