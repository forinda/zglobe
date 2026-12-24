//! The HTTP/1.1 server: accepts connections on `std.Io`, gives each request
//! its own arena, runs it through a `Router`, writes the response, and keeps
//! the connection open when the client asks. Every limit is checked before
//! memory is used for it, and every read and write has a deadline. It stops
//! gracefully on SIGINT, SIGTERM or `shutdown`.

const std = @import("std");
const Io = std.Io;
const http = @import("../http.zig");
const router = @import("../router.zig");
const wake = @import("wake.zig");

const log = std.log.scoped(.zglobe);

/// Every limit, with its default and what a client gets past it, is listed
/// in docs/limits.md.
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
    /// On shutdown, how long requests in flight get to finish. What is left
    /// then is closed.
    shutdown_timeout: Io.Duration = .fromSeconds(10),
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
        wake: wake.Wake,
        /// Open connections, against `max_connections`.
        active: std.atomic.Value(u32) = .init(0),
        /// Requests between a complete head and their response sent: what
        /// shutdown waits for.
        busy: std.atomic.Value(u32) = .init(0),
        /// Set on shutdown: each response after it closes its connection.
        stopping: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator, io: Io, options: Options) !Self {
            var listener = try options.address.listen(io, .{ .reuse_address = true });
            errdefer listener.deinit(io);
            return .{
                .gpa = gpa,
                .io = io,
                .options = options,
                .listener = listener,
                .wake = try .init(),
            };
        }

        pub fn deinit(s: *Self) void {
            s.listener.deinit(s.io);
            s.wake.deinit();
        }

        /// Ask `run` to stop gracefully. Safe from any thread.
        pub fn shutdown(s: *Self) void {
            s.wake.notify();
        }

        /// The port actually bound, useful when `options.address` asked for 0.
        pub fn port(s: *const Self) u16 {
            return s.listener.socket.address.getPort();
        }

        /// Serve until SIGINT, SIGTERM or `shutdown`, then stop gracefully:
        /// accept nothing new, let requests in flight finish for up to
        /// `shutdown_timeout`, close idle connections, and return, so the
        /// app's `defer`s and Debug's leak check run. Canceling it stops at
        /// once, without waiting.
        pub fn run(s: *Self) RunError!void {
            const io = s.io;
            const signals: wake.Signals = .install(s.wake);
            defer signals.restore();

            var group: Io.Group = .init;
            defer group.cancel(io); // idle connections and what outlived the timeout

            var accepting = try io.concurrent(accept, .{ s, &group });
            const woken = s.wake.wait(io);
            accepting.cancel(io) catch {};
            try woken;

            s.stopping.store(true, .release);
            const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = s.options.shutdown_timeout, .clock = .awake });
            while (s.busy.load(.acquire) > 0 and deadline.durationFromNow(io).raw.nanoseconds > 0)
                try io.sleep(.fromMilliseconds(5), .awake);
        }

        fn accept(s: *Self, group: *Io.Group) Io.Cancelable!void {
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

            // Bytes read but not yet used: the head, and with pipelining what
            // follows it. The slack past `max_head` is room to read a chunked
            // body into while the head still holds the request's path and headers.
            const buf = try s.gpa.alloc(u8, limits.max_head + chunk_read);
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
                            if (filled >= limits.max_head) return s.reject(stream, .bad_request);
                            const n = try readSome(io, stream, buf[filled..limits.max_head], deadline);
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
                _ = s.busy.fetchAdd(1, .acq_rel);
                defer _ = s.busy.fetchSub(1, .acq_rel);

                // Where the next request starts in `buf`, once this one's body is read.
                var used = parsed.head_len;
                if (request.chunked) {
                    var decoder: http.ChunkedDecoder = .{ .max_body = limits.max_body };
                    var body: std.ArrayList(u8) = .empty;
                    while (true) {
                        used += decoder.feed(arena.allocator(), &body, buf[used..filled]) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.BodyTooLarge => return s.reject(stream, .payload_too_large),
                            error.BadChunk => return s.reject(stream, .bad_request),
                        };
                        if (decoder.done()) break;
                        // All of it was used: read the next bytes over it.
                        used = parsed.head_len;
                        filled = parsed.head_len;
                        const n = try readSome(io, stream, buf[filled..], deadline);
                        if (n == 0) return;
                        filled += n;
                    }
                    request.body = body.items;
                    request.content_length = body.items.len;
                } else {
                    // What is already buffered, then the rest straight from the socket.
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
                    used += buffered;
                }

                var ctx: router.Context = .{
                    .arena = arena.allocator(),
                    .request = request,
                    .io = io,
                    .app_state = s.options.state,
                };
                var response = try App.handle(&ctx);

                const last = !request.keep_alive or served + 1 == s.options.max_requests_per_connection or
                    s.stopping.load(.acquire);
                response.close = last;
                // ponytail: the response is rendered into the arena, copying the body once;
                // send header and body as two buffers if big bodies make that copy matter.
                var out: Io.Writer.Allocating = .init(arena.allocator());
                response.write(request.method, &out.writer) catch |err| switch (err) {
                    error.InvalidHeaderValue => {
                        log.warn("{s} {s}: a response header is invalid", .{ @tagName(request.method), request.path });
                        return s.reject(stream, .internal_server_error);
                    },
                    error.WriteFailed => return error.OutOfMemory, // an allocating writer fails only on OOM
                };
                try s.send(stream, out.written());
                if (last) return;

                // Keep what came after this request for the next one. Only now:
                // the request's path and headers point into `buf` until here.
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

            // Lingering close: closing with the client's bytes unread resets
            // the connection, which can destroy the answer before the client
            // reads it. Stop sending, then drop what still arrives, for a
            // bounded time and number of bytes.
            stream.shutdown(s.io, .send) catch return;
            const deadline: Io.Clock.Timestamp = .fromNow(s.io, .{ .raw = linger_time, .clock = .awake });
            var sink: [1024]u8 = undefined;
            var drained: usize = 0;
            while (drained < linger_bytes) {
                const n = readSome(s.io, stream, &sink, deadline) catch return;
                if (n == 0) return;
                drained += n;
            }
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

pub const RunError = error{ Canceled, ConcurrencyUnavailable };

/// Arena memory a connection keeps between requests. More is given back, so
/// one large response does not pin its memory to the connection.
const retained_arena = 64 * 1024;
/// Room past `max_head` in a connection's buffer, to read chunked bodies into.
const chunk_read = 4096;
/// After an error answer, how long and how much of the client's request is
/// read and dropped before closing (see `reject`).
pub const linger_time: Io.Duration = .fromSeconds(1);
pub const linger_bytes = 64 * 1024;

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
