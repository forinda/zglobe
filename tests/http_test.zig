const std = @import("std");
const zg = @import("zglobe");
const http = zg.http;
const parseHead = http.parseHead;
const ParseError = http.ParseError;
const Parsed = http.Parsed;
const Method = http.Method;
const Response = http.Response;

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
    try testing.expect(p.request.keep_alive);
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
        .{ "GET / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n", error.UnsupportedTransferEncoding },
        .{ "GET / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", error.UnsupportedTransferEncoding },
        .{ "GET / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n", error.BadTransferEncoding },
        .{ "GET / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n", error.BadTransferEncoding },
        .{ "GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n", error.BadTransferEncoding },
        .{ "GET / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n", error.BadTransferEncoding },
        .{ "GET / HTTP/1.1\r\nHost: x\r\nContent-Length: 99999999999\r\n\r\n", error.BodyTooLarge },
        .{ "GET / HTTP/1.1\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: a b\r\n\r\n", error.BadHost },
        .{ "GET / HTTP/1.1\r\nHost: a/b\r\n\r\n", error.BadHost },
    };
    inline for (cases) |c| try testing.expectError(c[1], parseTest(c[0]));
}

test "Transfer-Encoding: chunked is read, in any case" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try parseHead(arena.allocator(), "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n\r\n", .{});
    try testing.expect(p.request.chunked);
    try testing.expectEqual(0, p.request.content_length);
}

/// Decode `input` fed in pieces of `step` bytes; the body and the bytes used.
fn decodeChunked(arena: std.mem.Allocator, input: []const u8, step: usize, max_body: usize) !struct { []const u8, usize } {
    var d: http.ChunkedDecoder = .{ .max_body = max_body };
    var body: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (!d.done()) {
        if (at == input.len) return error.Incomplete;
        const end = @min(at + step, input.len);
        at += try d.feed(arena, &body, input[at..end]);
    }
    return .{ body.items, at };
}

test "chunked bodies decode, fed whole or a byte at a time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "4\r\nWiki\r\n6;name=v\r\npedia \r\nE\r\nin \r\n\r\nchunks.\r\n0\r\nExpires: never\r\n\r\nNEXT";
    for ([_]usize{ 1, 2, 7, raw.len }) |step| {
        const body, const used = try decodeChunked(a, raw, step, 1024);
        try testing.expectEqualStrings("Wikipedia in \r\n\r\nchunks.", body);
        try testing.expectEqualStrings("NEXT", raw[used..]);
    }
    const empty, _ = try decodeChunked(a, "0\r\n\r\n", 1, 0);
    try testing.expectEqualStrings("", empty);
    try testing.expectError(error.Incomplete, decodeChunked(a, "5\r\nhel", 2, 1024));
}

test "hostile chunked bodies are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long_ext = "1;" ++ @as([300]u8, @splat('x')) ++ "\r\na\r\n0\r\n\r\n";
    const long_trailer = "0\r\nX: " ++ @as([5000]u8, @splat('y')) ++ "\r\n\r\n";
    for ([_][]const u8{
        "\r\n", // no size
        "-1\r\n", "+1\r\n", " 1\r\n", "0x1\r\n", "g\r\n", // not plain hex
        "1 \r\na\r\n0\r\n\r\n", // space after the size
        "1\na\r\n0\r\n\r\n", // bare LF after the size
        "1\rxa\r\n0\r\n\r\n", // bare CR after the size
        "1\r\naXa\r\n0\r\n\r\n", // no CRLF after the data
        "0\r\n\rx", // bare CR at the end
        "1\r\na\n0\r\n\r\n", // bare LF after the data
        "1\r\nab\r\n0\r\n\r\n", // more data than the size
        "0\r\n\n", // bare LF at the end
        "0\r\nX: y\nZ: w\r\n\r\n", // bare LF in a trailer
        "1;a\x00\r\na\r\n0\r\n\r\n", // control byte in an extension
        "11111111111111111\r\n", // 17 digits
        long_ext,
        long_trailer,
    }) |raw| try testing.expectError(error.BadChunk, decodeChunked(a, raw, 1, 1 << 20));

    // Past max_body, in one chunk or over several; and a size that would overflow.
    try testing.expectError(error.BodyTooLarge, decodeChunked(a, "b\r\n", 1, 10));
    try testing.expectError(error.BodyTooLarge, decodeChunked(a, "5\r\naaaaa\r\n6\r\n", 1, 10));
    try testing.expectError(error.BodyTooLarge, decodeChunked(a, "ffffffffffffffff\r\n", 1, 10));
}

test "keep-alive follows the version and Connection header" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(!(try parseHead(a, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{})).request.keep_alive);
    try testing.expect(!(try parseHead(a, "GET / HTTP/1.0\r\n\r\n", .{})).request.keep_alive);
    try testing.expect((try parseHead(a, "GET / HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n", .{})).request.keep_alive);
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

test "extra headers are written after the others and checked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var res: Response = .{ .status = .no_content };
    try res.addHeader(arena.allocator(), "X-Request-Id", "abc");
    try res.addHeader(arena.allocator(), "Vary", "Origin");
    res.close = true;
    try res.write(.GET, &w);
    try testing.expectEqualStrings("HTTP/1.1 204 No Content\r\nX-Request-Id: abc\r\nVary: Origin\r\nConnection: close\r\n\r\n", w.buffered());

    // A bad name or value, or a header the server owns, is refused before anything is written.
    for ([_][2][]const u8{
        .{ "X-A", "b\r\nSet-Cookie: x=1" },
        .{ "X A", "b" },
        .{ "X-A:", "b" },
        .{ "", "b" },
        .{ "Content-Length", "0" },
        .{ "transfer-encoding", "chunked" },
        .{ "Connection", "keep-alive" },
        .{ "Content-Type", "text/html" },
    }) |h| {
        w = .fixed(&buf);
        const bad: Response = .{ .headers = &.{.{ .name = h[0], .value = h[1] }} };
        try testing.expectError(error.InvalidHeaderValue, bad.write(.GET, &w));
        try testing.expectEqual(0, w.buffered().len);
    }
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
