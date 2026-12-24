//! HTTP/1.1 request heads and responses. The parser is strict and never
//! panics: any input gives a `Request` or an error. Everything it returns
//! points into the input bytes or the arena it is given.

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
    /// From `Content-Length`; 0 when absent.
    content_length: u64,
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
    /// Chunked bodies are not supported yet; answer 501.
    UnsupportedTransferEncoding,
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
    while (lines.next()) |line| {
        if (count == limits.max_headers) return error.TooManyHeaders;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadHeader;
        const name = line[0..colon];
        if (name.len == 0) return error.BadHeader;
        for (name) |c| if (!isTokenChar(c)) return error.BadHeader; // also rejects obs-fold
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) return error.UnsupportedTransferEncoding;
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
    if (hosts == 0 and std.mem.eql(u8, version, "HTTP/1.1")) return error.BadHost;

    const length = content_length orelse 0;
    if (length > limits.max_body) return error.BodyTooLarge;

    return .{
        .request = .{
            .method = method,
            .path = path,
            .query = query,
            .headers = headers[0..count],
            .content_length = length,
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

fn isSafeValue(v: []const u8) bool {
    for (v) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    return true;
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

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
    payload_too_large = 413,
    unprocessable_entity = 422,
    internal_server_error = 500,
    not_implemented = 501,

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
            .payload_too_large => "Payload Too Large",
            .unprocessable_entity => "Unprocessable Entity",
            .internal_server_error => "Internal Server Error",
            .not_implemented => "Not Implemented",
        };
    }
};

pub const Response = struct {
    status: Status = .ok,
    content_type: []const u8 = "text/plain; charset=utf-8",
    location: ?[]const u8 = null,
    /// Methods the path supports, for a 405: `GET, POST`.
    allow: ?[]const u8 = null,
    body: []const u8 = "",

    pub const WriteError = std.Io.Writer.Error || error{InvalidHeaderValue};

    /// Write the response to a request with this method, as HTTP/1.1 bytes.
    /// A CR, LF or other control byte in a header value is an error, so no
    /// value can split the response. A HEAD answer keeps `Content-Length` but
    /// sends no body; a 204 sends neither, so keep-alive never desyncs.
    pub fn write(r: Response, method: Method, w: *std.Io.Writer) WriteError!void {
        if (!isSafeValue(r.content_type)) return error.InvalidHeaderValue;
        if (r.location) |l| if (!isSafeValue(l)) return error.InvalidHeaderValue;
        if (r.allow) |a| if (!isSafeValue(a)) return error.InvalidHeaderValue;
        try w.print("HTTP/1.1 {d} {s}\r\n", .{ @intFromEnum(r.status), r.status.phrase() });
        const no_content = r.status == .no_content;
        if (!no_content) try w.print("Content-Type: {s}\r\nContent-Length: {d}\r\n", .{ r.content_type, r.body.len });
        if (r.location) |l| try w.print("Location: {s}\r\n", .{l});
        if (r.allow) |a| try w.print("Allow: {s}\r\n", .{a});
        try w.writeAll("\r\n");
        if (method != .HEAD and !no_content) try w.writeAll(r.body);
    }
};

// Tests

const testing = std.testing;

fn parseTest(bytes: []const u8) ParseError!Parsed {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    return parseHead(arena.allocator(), bytes, .{});
}

test "parses a request head" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const raw = "POST /posts?draft=1 HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello";
    const p = try parseHead(arena.allocator(), raw, .{});
    try testing.expectEqual(Method.POST, p.request.method);
    try testing.expectEqualStrings("/posts", p.request.path);
    try testing.expectEqualStrings("draft=1", p.request.query);
    try testing.expectEqualStrings("x", p.request.header("HOST").?);
    try testing.expectEqual(5, p.request.content_length);
    try testing.expectEqualStrings("hello", raw[p.head_len..]);
}

test "rejects hostile heads" {
    const cases = .{
        .{ "GET / HTTP/1.1\r\nHost: x\r\n", error.Incomplete },
        .{ "BREW / HTTP/1.1\r\n\r\n", error.UnknownMethod },
        .{ "GET /  HTTP/1.1\r\n\r\n", error.BadRequestLine },
        .{ "GET http://a/ HTTP/1.1\r\n\r\n", error.BadTarget },
        .{ "GET / HTTP/2\r\n\r\n", error.UnsupportedVersion },
        .{ "GET / HTTP/1.1\r\nBad Name: x\r\n\r\n", error.BadHeader },
        .{ "GET / HTTP/1.1\r\nA: b\nC: d\r\n\r\n", error.BadHeader },
        .{ "GET / HTTP/1.1\r\nA: b\r\n folded\r\n\r\n", error.BadHeader },
        .{ "GET / HTTP/1.1\r\nContent-Length: +5\r\n\r\n", error.BadContentLength },
        .{ "GET / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n", error.BadContentLength },
        .{ "GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", error.UnsupportedTransferEncoding },
        .{ "GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 99999999999\r\n\r\n", error.BodyTooLarge },
        .{ "GET / HTTP/1.1\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: a b\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: a/b\r\n\r\n", error.BadHost },
    };
    inline for (cases) |c| try testing.expectError(c[1], parseTest(c[0]));
}

test "limits head size and header count" {
    const xs: [16 * 1024]u8 = @splat('x');
    try testing.expectError(error.HeadTooLarge, parseTest("GET / HTTP/1.1\r\nA: " ++ xs ++ "\r\n\r\n"));

    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    try many.appendSlice(testing.allocator, "GET / HTTP/1.1\r\n");
    for (0..65) |_| try many.appendSlice(testing.allocator, "A: b\r\n");
    try many.appendSlice(testing.allocator, "\r\n");
    try testing.expectError(error.TooManyHeaders, parseTest(many.items));
}

test "writes a response" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (Response{ .status = .see_other, .location = "/posts/1" }).write(.GET, &w);
    try testing.expectEqualStrings(
        "HTTP/1.1 303 See Other\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 0\r\nLocation: /posts/1\r\n\r\n",
        w.buffered(),
    );
}

test "HEAD and 204 send no body" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (Response{ .body = "hello" }).write(.HEAD, &w);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\n\r\n", w.buffered());

    w = .fixed(&buf);
    try (Response{ .status = .no_content, .body = "ignored" }).write(.GET, &w);
    try testing.expectEqualStrings("HTTP/1.1 204 No Content\r\n\r\n", w.buffered());
}

test "a header value cannot split the response" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.InvalidHeaderValue, (Response{ .location = "/a\r\nSet-Cookie: x=1" }).write(.GET, &w));
    try testing.expectError(error.InvalidHeaderValue, (Response{ .content_type = "text/html\n" }).write(.GET, &w));
    try testing.expectEqual(0, w.buffered().len);
}

fn fuzzParse(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = parseHead(arena.allocator(), input, .{ .max_head = 1024 }) catch return;
    try testing.expect(p.head_len <= input.len);
}

test "fuzz: parser never crashes" {
    try testing.fuzz({}, fuzzParse, .{ .corpus = &.{
        "GET / HTTP/1.1\r\n\r\n",
        "POST /a?b HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc",
    } });
}
