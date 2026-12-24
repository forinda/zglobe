//! Request heads: a strict HTTP/1.1 parser that never panics. Any input
//! gives a `Request` or an error, and everything returned points into the
//! input bytes or the arena it is given.

const std = @import("std");

/// Hard limits, checked before anything is allocated.
pub const Limits = struct {
    max_head: usize = 16 * 1024,
    max_headers: usize = 64,
    max_body: usize = 2 * 1024 * 1024,
};

pub const Method = enum { GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS };

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Request = struct {
    method: Method,
    /// The path without the query, still percent-encoded.
    path: []const u8,
    /// The text after `?`, or empty.
    query: []const u8,
    headers: []const Header,
    /// From `Content-Length`; 0 when absent. For a chunked body, the
    /// decoded length once the server has read it.
    content_length: u64,
    /// `Transfer-Encoding: chunked`: the body follows as chunks.
    chunked: bool = false,
    /// Whether the client wants the connection kept open after this request:
    /// HTTP/1.1 unless `Connection: close`, HTTP/1.0 only with `keep-alive`.
    keep_alive: bool = false,
    body: []const u8 = "",

    /// The first header with this name, compared case-insensitively.
    pub fn header(r: Request, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

pub const ParseError = error{
    /// The head has not ended yet: read more bytes and try again.
    Incomplete,
    HeadTooLarge,
    TooManyHeaders,
    BodyTooLarge,
    BadRequestLine,
    UnknownMethod,
    BadTarget,
    UnsupportedVersion,
    BadHeader,
    /// HTTP/1.1 with no `Host`, more than one, or a malformed one.
    BadHost,
    BadContentLength,
    /// A transfer coding other than `chunked`; answer 501.
    UnsupportedTransferEncoding,
    /// `Transfer-Encoding` twice, with `Content-Length`, or on HTTP/1.0:
    /// how requests are smuggled past a proxy. Answer 400.
    BadTransferEncoding,
    OutOfMemory,
};

pub const Parsed = struct {
    request: Request,
    /// Bytes the head used, `\r\n\r\n` included. The body starts here.
    head_len: usize,
};

/// Parse a request head from the start of `bytes`.
pub fn parseHead(arena: std.mem.Allocator, bytes: []const u8, limits: Limits) ParseError!Parsed {
    const window = bytes[0..@min(bytes.len, limits.max_head)];
    const end = std.mem.indexOf(u8, window, "\r\n\r\n") orelse
        return if (bytes.len >= limits.max_head) error.HeadTooLarge else error.Incomplete;
    const head = window[0..end];

    // Lines end in CRLF only. A bare CR or LF, or any other control byte, is
    // how requests get smuggled: refuse it before reading anything.
    var check = std.mem.splitSequence(u8, head, "\r\n");
    while (check.next()) |line| for (line) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return error.BadHeader;

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const request_line = lines.first();

    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method_text = parts.next() orelse return error.BadRequestLine;
    const target = parts.next() orelse return error.BadRequestLine;
    const version = parts.next() orelse return error.BadRequestLine;
    if (parts.next() != null) return error.BadRequestLine;

    const method = std.meta.stringToEnum(Method, method_text) orelse return error.UnknownMethod;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0"))
        return error.UnsupportedVersion;
    if (target.len == 0 or target[0] != '/') return error.BadTarget;
    for (target) |c| if (c <= 0x20 or c >= 0x7f or c == '#') return error.BadTarget;

    const q = std.mem.indexOfScalar(u8, target, '?');
    const path = if (q) |i| target[0..i] else target;
    const query = if (q) |i| target[i + 1 ..] else "";

    const headers = try arena.alloc(Header, limits.max_headers);
    var count: usize = 0;
    var content_length: ?u64 = null;
    var hosts: usize = 0;
    var chunked = false;
    const is_11 = std.mem.eql(u8, version, "HTTP/1.1");
    var keep_alive = is_11;
    while (lines.next()) |line| {
        if (count == limits.max_headers) return error.TooManyHeaders;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadHeader;
        const name = line[0..colon];
        if (name.len == 0) return error.BadHeader;
        for (name) |c| if (!isTokenChar(c)) return error.BadHeader; // also rejects obs-fold
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (chunked) return error.BadTransferEncoding;
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) return error.UnsupportedTransferEncoding;
            chunked = true;
        }
        if (std.ascii.eqlIgnoreCase(name, "connection")) {
            var options = std.mem.tokenizeAny(u8, value, ", \t");
            while (options.next()) |o| {
                if (std.ascii.eqlIgnoreCase(o, "close")) keep_alive = false;
                if (std.ascii.eqlIgnoreCase(o, "keep-alive") and !is_11) keep_alive = true;
            }
        }
        if (std.ascii.eqlIgnoreCase(name, "host")) {
            hosts += 1;
            if (hosts > 1 or !isHostValue(value)) return error.BadHost;
        }
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const n = parseContentLength(value) orelse return error.BadContentLength;
            if (content_length) |prev| if (prev != n) return error.BadContentLength;
            content_length = n;
        }
        headers[count] = .{ .name = name, .value = value };
        count += 1;
    }

    // RFC 9112 section 3.2: HTTP/1.1 needs exactly one Host; HTTP/1.0 may omit it.
    if (hosts == 0 and is_11) return error.BadHost;

    if (chunked and (content_length != null or !is_11)) return error.BadTransferEncoding;
    const length = content_length orelse 0;
    if (length > limits.max_body) return error.BodyTooLarge;

    return .{
        .request = .{
            .method = method,
            .path = path,
            .query = query,
            .headers = headers[0..count],
            .content_length = length,
            .keep_alive = keep_alive,
            .chunked = chunked,
        },
        .head_len = end + 4,
    };
}

fn parseContentLength(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null; // no sign, no spaces
    return std.fmt.parseInt(u64, s, 10) catch null;
}

/// `host[:port]`: reg-name, IPv4 or `[IPv6]` characters only. Empty is allowed.
fn isHostValue(v: []const u8) bool {
    for (v) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._~!$&'()*+,;=:[]%", c) == null) return false;
    return true;
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}
