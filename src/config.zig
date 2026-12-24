//! Typed config from the environment and `.env`. See `config/load.zig`
//! and `config/dotenv.zig`.

const load_ = @import("config/load.zig");

pub const Options = load_.Options;
pub const Secret = load_.Secret;
pub const Error = load_.Error;
pub const load = load_.load;
pub const parse = load_.parse;
pub const parseDotenv = @import("config/dotenv.zig").parse;
