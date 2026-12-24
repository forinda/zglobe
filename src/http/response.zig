//! Responses and status codes, written as HTTP/1.1 bytes.

const std = @import("std");
const Method = @import("request.zig").Method;
const Header = @import("request.zig").Header;

pub const Status = enum(u16) {
    ok = 200,
    created = 201,
    no_content = 204,
    see_other = 303,
    bad_request = 400,
    unauthorized = 401,
    forbidden = 403,
    not_found = 404,
    method_not_allowed = 405,
    conflict = 409,
    payload_too_large = 413,
    unprocessable_entity = 422,
    internal_server_error = 500,
    not_implemented = 501,
    insufficient_storage = 507,

    pub fn phrase(s: Status) []const u8 {
        return switch (s) {
            .ok => "OK",
            .created => "Created",
            .no_content => "No Content",
            .see_other => "See Other",
            .bad_request => "Bad Request",
            .unauthorized => "Unauthorized",
            .forbidden => "Forbidden",
            .not_found => "Not Found",
            .method_not_allowed => "Method Not Allowed",
            .conflict => "Conflict",
            .payload_too_large => "Payload Too Large",
            .unprocessable_entity => "Unprocessable Entity",
            .internal_server_error => "Internal Server Error",
            .not_implemented => "Not Implemented",
            .insufficient_storage => "Insufficient Storage",
        };
    }
};

pub const Response = struct {
    status: Status = .ok,
    content_type: []const u8 = "text/plain; charset=utf-8",
    location: ?[]const u8 = null,
    /// Methods the path supports, for a 405: `GET, POST`.
    allow: ?[]const u8 = null,
    /// More headers, written after the others: `X-Request-Id`, CORS. Add
    /// one with `addHeader`. Names the fields above set, and the framing
    /// headers, are refused when writing: see `write`.
    headers: []const Header = &.{},
    /// Set by the server when it will close the connection after this response.
    close: bool = false,
    body: []const u8 = "",

    pub const WriteError = std.Io.Writer.Error || error{InvalidHeaderValue};

    /// The first extra header with this name, compared case-insensitively.
    pub fn header(r: Response, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// Add a header, copying the list into `arena`.
    pub fn addHeader(r: *Response, arena: std.mem.Allocator, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        r.headers = try std.mem.concat(arena, Header, &.{ r.headers, &.{.{ .name = name, .value = value }} });
    }

    /// Write the response to a request with this method, as HTTP/1.1 bytes.
    /// A CR, LF or other control byte in a header value is an error, so no
    /// value can split the response. An extra header must have a token name
    /// and must not be `Content-Length`, `Content-Type`, `Transfer-Encoding`
    /// or `Connection`, which the server owns. A HEAD answer keeps `Content-Length` but
    /// sends no body; a 204 sends neither, so keep-alive never desyncs.
    pub fn write(r: Response, method: Method, w: *std.Io.Writer) WriteError!void {
        if (!isSafeValue(r.content_type)) return error.InvalidHeaderValue;
        if (r.location) |l| if (!isSafeValue(l)) return error.InvalidHeaderValue;
        if (r.allow) |a| if (!isSafeValue(a)) return error.InvalidHeaderValue;
        for (r.headers) |h| if (!isSafeName(h.name) or !isSafeValue(h.value)) return error.InvalidHeaderValue;
        try w.print("HTTP/1.1 {d} {s}\r\n", .{ @backingInt(r.status), r.status.phrase() });
        const no_content = r.status == .no_content;
        if (!no_content) try w.print("Content-Type: {s}\r\nContent-Length: {d}\r\n", .{ r.content_type, r.body.len });
        if (r.location) |l| try w.print("Location: {s}\r\n", .{l});
        if (r.allow) |a| try w.print("Allow: {s}\r\n", .{a});
        for (r.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        if (r.close) try w.writeAll("Connection: close\r\n");
        try w.writeAll("\r\n");
        if (method != .HEAD and !no_content) try w.writeAll(r.body);
    }
};

fn isSafeValue(v: []const u8) bool {
    for (v) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    return true;
}

/// A token (RFC 9110), and not a header the server writes itself.
fn isSafeName(n: []const u8) bool {
    if (n.len == 0) return false;
    for (n) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    for ([_][]const u8{ "content-length", "content-type", "transfer-encoding", "connection" }) |owned|
        if (std.ascii.eqlIgnoreCase(n, owned)) return false;
    return true;
}
