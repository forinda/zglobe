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

const TestApp = router.Router(.{
    .{ .GET, "/", hello },
    .{ .POST, "/echo", echo },
    .{ .GET, "/fail", fail },
    .{ .GET, "/big", big },
});

const TestServer = Server(TestApp);

fn startTest(options: Options) !struct { *TestServer, Io.Future(Io.Cancelable!void) } {
    const s = try testing.allocator.create(TestServer);
    errdefer testing.allocator.destroy(s);
    s.* = try .init(testing.allocator, testing.io, options);
    errdefer s.deinit();
    return .{ s, try testing.io.concurrent(TestServer.run, .{s}) };
}

fn stopTest(s: *TestServer, future: *Io.Future(Io.Cancelable!void)) void {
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
    const got = try exchange(s, "GET / HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nping" ++
        "HEAD / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\n\r\nhello" ++
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 8\r\n\r\ngot ping" ++
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 5\r\nConnection: close\r\n\r\n",
        got,
    );
}

test "bad requests get an error and a closed connection" {
    const s, var future = try startTest(.{ .address = try .parse("127.0.0.1", 0) });
    defer stopTest(s, &future);

    var out: [2048]u8 = undefined;
    try testing.expectStringStartsWith(try exchange(s, "GET / HTTP/1.1\r\n\r\n", &out), "HTTP/1.1 400 Bad Request\r\n");
    try testing.expectStringStartsWith(try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 99999999\r\n\r\n", &out), "HTTP/1.1 413 Payload Too Large\r\n");
    try testing.expectStringStartsWith(try exchange(s, "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", &out), "HTTP/1.1 501 Not Implemented\r\n");
    testing.log_level = .err; // the 500 logs a warning on purpose; the runner resets it per test
    try testing.expectStringStartsWith(try exchange(s, "GET /fail HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out), "HTTP/1.1 500 Internal Server Error\r\n");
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
