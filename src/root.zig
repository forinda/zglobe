//! Z Globe: a web framework for Zig that makes APIs easy to build. The plan is in README.md
//! and docs/modules.md. Built so far: the HTTP parser and server, the router
//! with groups and middleware, schemas, typed config and an in-process test client.

/// The framework's version.
pub const version = "0.0.1";

pub const config = @import("config.zig");
pub const http = @import("http.zig");
pub const router = @import("router.zig");
pub const schema = @import("schema.zig");
pub const server = @import("server.zig");
pub const testing = @import("testing.zig");

pub const Context = router.Context;
pub const State = router.State;
pub const health = router.health;
pub const Router = router.Router;
pub const Body = router.Body;
pub const Query = router.Query;
pub const group = router.group;
pub const cors = router.cors;
pub const Server = server.Server;
pub const Request = http.Request;
pub const Response = http.Response;
pub const String = schema.String;
pub const Int = schema.Int;
pub const Float = schema.Float;
pub const Email = schema.Email;
pub const Url = schema.Url;
pub const Uuid = schema.Uuid;
pub const Enum = schema.Enum;
pub const OneOf = schema.OneOf;
pub const List = schema.List;
pub const Rule = schema.Rule;

test {
    @import("std").testing.refAllDecls(@This());
}
