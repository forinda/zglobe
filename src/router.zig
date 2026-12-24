//! Routing: a compile-time route table and the per-request context. See
//! `router/table.zig` and `router/context.zig`; groups, middleware, CORS,
//! problem answers and request ids each have their own file.

pub const Context = @import("router/context.zig").Context;
pub const State = @import("router/context.zig").State;
pub const health = @import("router/health.zig").health;
pub const Router = @import("router/table.zig").Router;
pub const Body = @import("router/extract.zig").Body;
pub const Query = @import("router/extract.zig").Query;
pub const group = @import("router/group.zig").group;
pub const GroupOptions = @import("router/group.zig").Options;
pub const cors = @import("router/cors.zig").cors;
pub const CorsOptions = @import("router/cors.zig").Options;
pub const problem = @import("router/problem.zig").problem;
pub const max_request_id_len = @import("router/request_id.zig").max_len;
pub const statusOf = @import("router/problem.zig").statusOf;
