//! The HTTP/1.1 server. See `server/serve.zig` for connections, limits and
//! deadlines, and `server/wake.zig` for graceful shutdown.

const serve = @import("server/serve.zig");

pub const Options = serve.Options;
pub const Server = serve.Server;
pub const RunError = serve.RunError;
