//! The HTTP/1.1 server: accepts connections on `std.Io`, gives each request
//! its own arena, runs it through a `Router`, writes the response, and keeps
//! the connection open when the client asks. Every limit is checked before
//! memory is used for it, and every read and write has a deadline.

const std = @import("std");
const Io = std.Io;
const http = @import("http.zig");
const router = @import("router.zig");

const log = std.log.scoped(.zglobe);

pub const Options = struct {
    address: Io.net.IpAddress,
    limits: http.Limits = .{},
    /// Time to read one whole request (head and body), idle keep-alive
    /// included. A slow or silent client is dropped when it runs out.
    request_timeout: Io.Duration = .fromSeconds(10),
    /// Time to send one whole response. A client that stops reading is
    /// dropped when it runs out, so it cannot hold a connection slot.
    write_timeout: Io.Duration = .fromSeconds(10),
    /// Connections served at once; more are closed on accept.
    max_connections: u32 = 1024,
    /// Requests served on one connection before it is closed.
    max_requests_per_connection: u32 = 1000,
    /// Shared app state handed to every handler: `.state = .of(&store)`.
    /// It must outlive the server, and the handlers that change it must lock.
    state: ?router.State = null,
};

/// A server for an app built with `zg.Router(...)`.
pub fn Server(comptime App: type) type {
    return struct {
        gpa: std.mem.Allocator,
        io: Io,
        options: Options,
        listener: Io.net.Server,
        active: std.atomic.Value(u32) = .init(0),

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator, io: Io, options: Options) !Self {
            return .{
                .gpa = gpa,
                .io = io,
                .options = options,
                .listener = try options.address.listen(io, .{ .reuse_address = true }),
            };
        }

        pub fn deinit(s: *Self) void {
            s.listener.deinit(s.io);
        }

        /// The port actually bound, useful when `options.address` asked for 0.
        pub fn port(s: *const Self) u16 {
            return s.listener.socket.address.getPort();
        }

        /// Accept connections until canceled.
        pub fn run(s: *Self) Io.Cancelable!void {
            var group: Io.Group = .init;
            defer group.cancel(s.io);

            while (true) {
                const stream = s.listener.accept(s.io) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => {
                        log.err("accept failed: {t}", .{err});
                        // Out of file descriptors and the like: back off instead of spinning.
                        try s.io.sleep(.fromMilliseconds(50), .awake);
                        continue;
                    },
                };
                if (s.active.fetchAdd(1, .monotonic) >= s.options.max_connections) {
                    _ = s.active.fetchSub(1, .monotonic);
                    stream.close(s.io);
                    continue;
                }
                group.concurrent(s.io, serveConnection, .{ s, stream }) catch {
                    _ = s.active.fetchSub(1, .monotonic);
                    stream.close(s.io);
                };
            }
        }

        fn serveConnection(s: *Self, stream: Io.net.Stream) Io.Cancelable!void {
            defer _ = s.active.fetchSub(1, .monotonic);
            defer stream.close(s.io);
            s.connection(stream) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {}, // timeouts, resets and closed peers end the connection quietly
            };
        }

        fn connection(s: *Self, stream: Io.net.Stream) !void {
            const io = s.io;
            const limits = s.options.limits;

            // Bytes read but not yet used: the head, and with pipelining what follows it.
            const buf = try s.gpa.alloc(u8, limits.max_head);
            defer s.gpa.free(buf);
            var filled: usize = 0;

            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();

            var served: u32 = 0;
            while (served < s.options.max_requests_per_connection) : (served += 1) {
                _ = arena.reset(.{ .retain_with_limit = retained_arena });
                const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = s.options.request_timeout, .clock = .awake });

                // Read until the head is complete.
                const parsed = while (true) {
                    if (http.parseHead(arena.allocator(), buf[0..filled], limits)) |p| break p else |err| switch (err) {
                        error.Incomplete => {
                            if (filled == buf.len) return s.reject(stream, .bad_request);
                            const n = try readSome(io, stream, buf[filled..], deadline);
                            if (n == 0) return; // peer closed between requests
                            filled += n;
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BodyTooLarge => return s.reject(stream, .payload_too_large),
                        error.UnsupportedTransferEncoding => return s.reject(stream, .not_implemented),
                        else => return s.reject(stream, .bad_request),
                    }
                };
                var request = parsed.request;

                // The body: what is already buffered, then the rest straight from the socket.
                const body_len: usize = @intCast(request.content_length); // <= limits.max_body
                const body = try arena.allocator().alloc(u8, body_len);
                const buffered = @min(filled - parsed.head_len, body_len);
                @memcpy(body[0..buffered], buf[parsed.head_len..][0..buffered]);
                var got = buffered;
                while (got < body_len) {
                    const n = try readSome(io, stream, body[got..], deadline);
                    if (n == 0) return;
                    got += n;
                }
                request.body = body;

                var ctx: router.Context = .{
                    .arena = arena.allocator(),
                    .request = request,
                    .io = io,
                    .app_state = s.options.state,
                };
                var response = App.dispatch(&ctx) catch |err| blk: {
                    log.warn("{s} {s}: {t}", .{ @tagName(request.method), request.path, err });
                    break :blk http.Response{ .status = .internal_server_error, .body = "Internal Server Error" };
                };

                const last = !request.keep_alive or served + 1 == s.options.max_requests_per_connection;
                response.close = last;
                // ponytail: the response is rendered into the arena, copying the body once;
                // send header and body as two buffers if big bodies make that copy matter.
                var out: Io.Writer.Allocating = .init(arena.allocator());
                response.write(request.method, &out.writer) catch |err| switch (err) {
                    error.InvalidHeaderValue => {
                        log.warn("{s} {s}: response header has a control byte", .{ @tagName(request.method), request.path });
                        return s.reject(stream, .internal_server_error);
                    },
                    error.WriteFailed => return error.OutOfMemory, // an allocating writer fails only on OOM
                };
                try s.send(stream, out.written());
                if (last) return;

                // Keep what came after this request for the next one. Only now:
                // the request's path and headers point into `buf` until here.
                const used = parsed.head_len + buffered;
                std.mem.copyForwards(u8, buf, buf[used..filled]);
                filled -= used;
            }
        }

        /// Answer a request that cannot be served, then close.
        fn reject(s: *Self, stream: Io.net.Stream, status: http.Status) void {
            var buf: [256]u8 = undefined;
            var w: Io.Writer = .fixed(&buf);
            const r: http.Response = .{ .status = status, .body = status.phrase(), .close = true };
            r.write(.GET, &w) catch return;
            s.send(stream, w.buffered()) catch return;
        }

        /// Send all of `bytes` before `write_timeout` runs out.
        ///
        /// Bulk data goes out with non-blocking sends, which never block.
        /// When the socket is full, one byte goes through std's timed write:
        /// it waits, under the deadline and cancellably, for the socket to be
        /// writable, and one byte always fits once it is. No send can block
        /// past the deadline, whatever the socket's buffer sizes.
        fn send(s: *Self, stream: Io.net.Stream, bytes: []const u8) !void {
            const deadline: Io.Clock.Timestamp = .fromNow(s.io, .{ .raw = s.options.write_timeout, .clock = .awake });
            var rest = bytes;
            while (rest.len > 0) {
                if (try sendNow(stream, rest)) |n| {
                    rest = rest[n..];
                    continue;
                }
                const one = [_][]const u8{rest[0..1]};
                const result = try s.io.operateTimeout(.{ .net_write = .{
                    .socket_handle = stream.socket.handle,
                    .data = &one,
                } }, .{ .deadline = deadline });
                rest = rest[try result.net_write..];
            }
        }
    };
}

/// Arena memory a connection keeps between requests. More is given back, so
/// one large response does not pin its memory to the connection.
const retained_arena = 64 * 1024;

/// Send what fits right now without blocking. `null` means the socket is full.
// ponytail: POSIX only (MSG_DONTWAIT); Windows needs its own non-blocking send.
fn sendNow(stream: Io.net.Stream, bytes: []const u8) error{ConnectionClosed}!?usize {
    const posix = std.posix;
    while (true) {
        const rc = posix.system.sendto(stream.socket.handle, bytes.ptr, bytes.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => return null,
            else => return error.ConnectionClosed, // reset, broken pipe and the like
        }
    }
}

/// One read with a deadline. Returns 0 when the peer has closed.
fn readSome(io: Io, stream: Io.net.Stream, dest: []u8, deadline: Io.Clock.Timestamp) !usize {
    var bufs = [_][]u8{dest};
    const result = try io.operateTimeout(.{ .net_read = .{
        .socket_handle = stream.socket.handle,
        .data = &bufs,
    } }, .{ .deadline = deadline });
    return (try result.net_read).data_len;
}
