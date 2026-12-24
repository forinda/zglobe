const std = @import("std");
const Io = std.Io;
const zg = @import("zglobe");
const http = zg.http;
const router = zg.router;
const Server = zg.Server;
const Options = zg.server.Options;

const testing = std.testing;

fn hello(ctx: *router.Context) !http.Response {
    return ctx.text("hello", .{});
}
fn echo(ctx: *router.Context) !http.Response {
    return ctx.text("got {s}", .{ctx.request.body});
}
fn fail(_: *router.Context) !http.Response {
    return error.Boom;
}
fn big(ctx: *router.Context) !http.Response {
    const body = try ctx.arena.alloc(u8, 32 * 1024 * 1024);
    @memset(body, 'x');
    return .{ .body = body };
}

fn slow(ctx: *router.Context) !http.Response {
    try ctx.io.sleep(.fromMilliseconds(300), .awake);
    return ctx.text("slow", .{});
}
fn stuck(ctx: *router.Context) !http.Response {
    try ctx.io.sleep(.fromSeconds(30), .awake);
    return ctx.text("never", .{});
}

const TestApp = router.Router(.{
    .{ .GET, "/slow", slow },
    .{ .GET, "/stuck", stuck },
    .{ .GET, "/", hello },
    .{ .POST, "/echo", echo },
    .{ .GET, "/fail", fail },
    .{ .GET, "/big", big },
});

const TestServer = Server(TestApp);

fn startTest(options: Options) !struct { *TestServer, Io.Future(zg.server.RunError!void) } {
    const s = try testing.allocator.create(TestServer);
    errdefer testing.allocator.destroy(s);
    s.* = try .init(testing.allocator, testing.io, options);
    errdefer s.deinit();
    return .{ s, try testing.io.concurrent(TestServer.run, .{s}) };
}

fn stopTest(s: *TestServer, future: *Io.Future(zg.server.RunError!void)) void {
    future.cancel(testing.io) catch {};
    s.deinit();
    testing.allocator.destroy(s);
}

/// Send `raw`, then read until the server closes the connection.
fn exchange(s: *TestServer, raw: []const u8, out: []u8) ![]const u8 {
    const io = testing.io;
    const address: Io.net.IpAddress = try .parse("127.0.0.1", s.port());
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var send: [1024]u8 = undefined;
    var w = stream.writer(io, &send);
    try w.interface.writeAll(raw);
    try w.interface.flush();

    var recv: [1024]u8 = undefined;
    var r = stream.reader(io, &recv);
    const n = try r.interface.readSliceShort(out);
    return out[0..n];
}

test "serves keep-alive, pipelined requests, bodies and HEAD" {
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0) });
    defer stopTest(s, &future);

    var out: [2048]u8 = undefined;
    // Each request names its id, so the answer's `X-Request-Id` is known.
    const got = try exchange(s, "GET / HTTP/1.1\r\nHost: x\r\nX-Request-Id: a\r\n\r\n" ++
        "POST /echo HTTP/1.1\r\nHost: x\r\nX-Request-Id: b\r\nContent-Length: 4\r\n\r\nping" ++
        "HEAD / HTTP/1.1\r\nHost: x\r\nX-Request-Id: c\r\nConnection: close\r\n\r\n", &out);
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\nX-Request-Id: a\r\n\r\nhello" ++
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 8\r\nX-Request-Id: b\r\n\r\ngot ping" ++
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\nX-Request-Id: c\r\nConnection: close\r\n\r\n",
        got,
    );
}

test "chunked bodies are decoded, pipelined requests after them kept" {
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0) });
    defer stopTest(s, &future);

    var out: [2048]u8 = undefined;
    const got = try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nX-Request-Id: a\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "3\r\npin\r\n1;x=y\r\ng\r\n0\r\nT: v\r\n\r\n" ++
        "GET / HTTP/1.1\r\nHost: x\r\nX-Request-Id: b\r\nConnection: close\r\n\r\n", &out);
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 8\r\nX-Request-Id: a\r\n\r\ngot ping" ++
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\nX-Request-Id: b\r\nConnection: close\r\n\r\nhello",
        got,
    );
}

test "a chunked body larger than the read buffer, sent slowly, arrives whole" {
    const io = testing.io;
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0), .limits = .{ .max_head = 256, .max_body = 64 * 1024 } });
    defer stopTest(s, &future);

    const address: Io.net.IpAddress = try .parse("127.0.0.1", s.port());
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var send: [256]u8 = undefined;
    var w = stream.writer(io, &send);
    try w.interface.writeAll("POST /echo HTTP/1.1\r\nHost: x\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n");
    // 40 chunks of 1000 bytes: ten times the 4 KiB read room.
    const chunk: [1000]u8 = @splat('z');
    for (0..40) |_| {
        try w.interface.print("3e8\r\n{s}\r\n", .{&chunk});
        try w.interface.flush();
    }
    try w.interface.writeAll("0\r\n\r\n");
    try w.interface.flush();

    var recv: [1024]u8 = undefined;
    var r = stream.reader(io, &recv);
    const all = try r.interface.allocRemaining(testing.allocator, .unlimited);
    defer testing.allocator.free(all);
    try testing.expectStringStartsWith(all, "HTTP/1.1 200 OK\r\n");
    try testing.expect(std.mem.endsWith(u8, all, "got " ++ @as([40_000]u8, @splat('z'))));

    // Over max_body: a 413.
    var out: [256]u8 = undefined;
    try testing.expectStringStartsWith(try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n10001\r\n", &out), "HTTP/1.1 413 Payload Too Large\r\n");
}

test "bad requests get an error and a closed connection" {
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0) });
    defer stopTest(s, &future);

    var out: [2048]u8 = undefined;
    try testing.expectStringStartsWith(try exchange(s, "GET / HTTP/1.1\r\n\r\n", &out), "HTTP/1.1 400 Bad Request\r\n");
    try testing.expectStringStartsWith(try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 99999999\r\n\r\n", &out), "HTTP/1.1 413 Payload Too Large\r\n");
    try testing.expectStringStartsWith(try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n", &out), "HTTP/1.1 501 Not Implemented\r\n");
    // Smuggling: Content-Length with chunked, and a chunk size that is not hex.
    try testing.expectStringStartsWith(try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", &out), "HTTP/1.1 400 Bad Request\r\n");
    try testing.expectStringStartsWith(try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nz\r\n", &out), "HTTP/1.1 400 Bad Request\r\n");
    testing.log_level = .err; // the 500 logs a warning on purpose; the runner resets it per test
    try testing.expectStringStartsWith(try exchange(s, "GET /fail HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out), "HTTP/1.1 500 Internal Server Error\r\n");
}

test "a head over max_head is a 400" {
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0), .limits = .{ .max_head = 128 } });
    defer stopTest(s, &future);

    var out: [512]u8 = undefined;
    const long = "GET / HTTP/1.1\r\nHost: x\r\nX-Pad: " ++ @as([200]u8, @splat('p')) ++ "\r\n\r\n";
    try testing.expectStringStartsWith(try exchange(s, long, &out), "HTTP/1.1 400 Bad Request\r\n");
    try testing.expectStringStartsWith(try exchange(s, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out), "HTTP/1.1 200 OK");
}

test "max_requests_per_connection closes the connection after that many" {
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0), .max_requests_per_connection = 2 });
    defer stopTest(s, &future);

    var out: [1024]u8 = undefined;
    const req = "GET / HTTP/1.1\r\nHost: x\r\nX-Request-Id: r\r\n\r\n";
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\nX-Request-Id: r\r\n\r\nhello" ++
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\nX-Request-Id: r\r\nConnection: close\r\n\r\nhello",
        try exchange(s, req ++ req ++ req, &out), // the third is never answered
    );
}

test "max_connections closes connections past it on accept" {
    const io = testing.io;
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0), .max_connections = 1 });
    defer stopTest(s, &future);

    // The one slot, held open by an idle keep-alive connection.
    const address: Io.net.IpAddress = try .parse("127.0.0.1", s.port());
    const held = try address.connect(io, .{ .mode = .stream });
    var out: [256]u8 = undefined;
    var send: [256]u8 = undefined;
    var w = held.writer(io, &send);
    try w.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    try w.interface.flush();
    var recv: [256]u8 = undefined;
    var r = held.reader(io, &recv);
    _ = try r.interface.takeDelimiterInclusive('o'); // "HTTP/1.1 200 O": it is being served

    // A second connection is closed at once, before it sends anything.
    {
        const extra = try address.connect(io, .{ .mode = .stream });
        defer extra.close(io);
        var extra_recv: [64]u8 = undefined;
        var er = extra.reader(io, &extra_recv);
        var got: [64]u8 = undefined;
        try testing.expectEqual(0, try er.interface.readSliceShort(&got));
    }

    // Freed: a new connection is served again (the slot frees as the server sees the close).
    held.close(io);
    var tries: usize = 0;
    while (true) : (tries += 1) {
        // Still full, the connection is closed with the request unread: a reset.
        const got = exchange(s, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out) catch |err| switch (err) {
            error.ReadFailed => "",
            else => return err,
        };
        if (got.len > 0) break try testing.expectStringStartsWith(got, "HTTP/1.1 200 OK");
        if (tries == 100) return error.SlotNeverFreed;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "a silent client is dropped at the request timeout" {
    const s, var future = try startTest(.{
        .address = try .parse("127.0.0.1", 0),
        .request_timeout = .fromMilliseconds(100),
    });
    defer stopTest(s, &future);

    var out: [64]u8 = undefined;
    // Half a head, then silence: the server closes without answering.
    try testing.expectEqualStrings("", try exchange(s, "GET / HTTP/1.1\r\nHo", &out));
}

test "a client that never reads is dropped at the write timeout" {
    const s, var future = try startTest(.{
        .address = try .parse("127.0.0.1", 0),
        .write_timeout = .fromMilliseconds(200),
    });
    defer stopTest(s, &future);
    const io = testing.io;

    const address: Io.net.IpAddress = try .parse("127.0.0.1", s.port());
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var send: [256]u8 = undefined;
    var w = stream.writer(io, &send);
    try w.interface.writeAll("GET /big HTTP/1.1\r\nHost: x\r\n\r\n");
    try w.interface.flush();

    // Never read. 32 MiB cannot fit in the socket buffers, so the server's
    // write stalls until its deadline, then it gives the slot back.
    var waited: usize = 0;
    while (s.active.load(.monotonic) != 0) : (waited += 1) {
        if (waited == 100) return error.ConnectionNotDropped; // 5 s
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

test "a client that reads a little, with a small window, then stalls is dropped" {
    const s, var future = try startTest(.{
        .address = try .parse("127.0.0.1", 0),
        .write_timeout = .fromMilliseconds(200),
    });
    defer stopTest(s, &future);
    const io = testing.io;

    const address: Io.net.IpAddress = try .parse("127.0.0.1", s.port());
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    // A tiny receive window keeps the server's send queue small, which is
    // where a "writable" socket can have less free space than one big send.
    const small: c_int = 2048;
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&small));

    var send: [256]u8 = undefined;
    var w = stream.writer(io, &send);
    try w.interface.writeAll("GET /big HTTP/1.1\r\nHost: x\r\n\r\n");
    try w.interface.flush();

    var recv: [4096]u8 = undefined;
    var r = stream.reader(io, &recv);
    var some: [1024]u8 = undefined;
    _ = try r.interface.readSliceShort(&some); // read a little, then stall

    var waited: usize = 0;
    while (s.active.load(.monotonic) != 0) : (waited += 1) {
        if (waited == 100) return error.ConnectionNotDropped; // 5 s
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

/// Wait until `s.busy` is `n`: a request has reached its handler.
fn waitBusy(s: *TestServer, n: u32) !void {
    var waited: usize = 0;
    while (s.busy.load(.acquire) != n) : (waited += 1) {
        if (waited == 500) return error.NeverBusy; // 5 s
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
}

fn freeTest(s: *TestServer) void {
    s.deinit();
    testing.allocator.destroy(s);
}

fn elapsedMs(since: Io.Clock.Timestamp) i96 {
    return @divTrunc(since.untilNow(testing.io).raw.nanoseconds, std.time.ns_per_ms);
}

test "shutdown lets a request in flight finish, closes it, then run returns" {
    const io = testing.io;
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0) });
    defer freeTest(s);
    errdefer future.cancel(io) catch {};

    var out: [512]u8 = undefined;
    var call = try io.concurrent(exchange, .{ s, "GET /slow HTTP/1.1\r\nHost: x\r\nX-Request-Id: s\r\n\r\n", &out });
    errdefer _ = call.cancel(io) catch {};
    try waitBusy(s, 1);
    s.shutdown();

    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 4\r\nX-Request-Id: s\r\nConnection: close\r\n\r\nslow",
        try call.await(io),
    );
    try future.await(io);
}

test "an idle keep-alive connection does not hold up shutdown" {
    const io = testing.io;
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0) });
    defer freeTest(s);
    errdefer future.cancel(io) catch {};

    const address: Io.net.IpAddress = try .parse("127.0.0.1", s.port());
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var send: [256]u8 = undefined;
    var w = stream.writer(io, &send);
    try w.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\nX-Request-Id: i\r\n\r\n");
    try w.interface.flush();
    var recv: [256]u8 = undefined;
    var r = stream.reader(io, &recv);
    const response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\nX-Request-Id: i\r\n\r\nhello";
    var got: [response.len]u8 = undefined;
    try r.interface.readSliceAll(&got);
    try testing.expectEqualStrings(response, &got);

    // The connection now waits for its next request, for up to 10 s.
    const start: Io.Clock.Timestamp = .now(io, .awake);
    s.shutdown();
    try future.await(io);
    try testing.expect(elapsedMs(start) < 2000);
    var rest: [16]u8 = undefined;
    try testing.expectEqual(0, try r.interface.readSliceShort(&rest)); // closed
}

test "shutdown_timeout bounds a request that does not finish" {
    const io = testing.io;
    const s, var future = try startTest(.{
        .address = try .parse("127.0.0.1", 0),
        .shutdown_timeout = .fromMilliseconds(100),
    });
    defer freeTest(s);
    errdefer future.cancel(io) catch {};

    var out: [512]u8 = undefined;
    var call = try io.concurrent(exchange, .{ s, "GET /stuck HTTP/1.1\r\nHost: x\r\n\r\n", &out });
    errdefer _ = call.cancel(io) catch {};
    try waitBusy(s, 1);

    const start: Io.Clock.Timestamp = .now(io, .awake);
    s.shutdown();
    try future.await(io);
    try testing.expect(elapsedMs(start) < 2000);
    try testing.expectEqualStrings("", try call.await(io)); // closed without an answer
}

test "SIGINT stops run gracefully" {
    const io = testing.io;
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0) });
    defer freeTest(s);
    errdefer future.cancel(io) catch {};

    // An answer means run is accepting, so its signal handlers are in place.
    var out: [512]u8 = undefined;
    try testing.expectStringStartsWith(try exchange(s, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out), "HTTP/1.1 200 OK");
    try std.posix.raise(.INT);
    try future.await(io);
}
