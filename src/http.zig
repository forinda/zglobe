//! HTTP/1.1: request heads in, responses out. See `http/request.zig` and
//! `http/response.zig`; chunked bodies in `http/chunked.zig`.

const request = @import("http/request.zig");
const response = @import("http/response.zig");

pub const Limits = request.Limits;
pub const Method = request.Method;
pub const Header = request.Header;
pub const Request = request.Request;
pub const ParseError = request.ParseError;
pub const Parsed = request.Parsed;
pub const parseHead = request.parseHead;

pub const ChunkedDecoder = @import("http/chunked.zig").Decoder;
pub const max_chunk_size_line = @import("http/chunked.zig").max_size_line;
pub const max_chunk_trailers = @import("http/chunked.zig").max_trailers;

pub const Status = response.Status;
pub const Response = response.Response;
