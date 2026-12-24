//! Asking a running server to stop: from a signal handler, another thread
//! or a test. A pipe carries the request, since writing to one is safe
//! inside a signal handler and reading it is a cancelable `Io` wait.

const std = @import("std");
const posix = std.posix;
const Io = std.Io;

// ponytail: POSIX only, like the server's send; Windows needs its own wake (D4).
pub const Wake = struct {
    fds: [2]posix.fd_t,

    pub fn init() error{SystemResources}!Wake {
        var fds: [2]posix.fd_t = undefined;
        if (posix.errno(posix.system.pipe(&fds)) != .SUCCESS) return error.SystemResources;
        return .{ .fds = fds };
    }

    pub fn deinit(w: Wake) void {
        _ = posix.system.close(w.fds[0]);
        _ = posix.system.close(w.fds[1]);
    }

    /// Ask the server to stop. Safe from any thread and in a signal handler.
    pub fn notify(w: Wake) void {
        write(w.fds[1]);
    }

    /// Wait until `notify`. A failed read stops the server too, rather than
    /// leaving it unstoppable.
    pub fn wait(w: Wake, io: Io) Io.Cancelable!void {
        const file: Io.File = .{ .handle = w.fds[0], .flags = .{ .nonblocking = false } };
        var byte: [1]u8 = undefined;
        var bufs = [_][]u8{&byte};
        _ = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        };
    }
};

fn write(fd: posix.fd_t) void {
    const byte = [1]u8{1};
    _ = posix.system.write(fd, &byte, 1);
}

/// Where SIGINT and SIGTERM go: the wake pipe of the server that installed
/// the handlers last, or -1.
var target: std.atomic.Value(posix.fd_t) = .init(-1);

fn onSignal(_: posix.SIG) callconv(.c) void {
    const fd = target.load(.acquire);
    if (fd >= 0) write(fd);
}

/// SIGINT and SIGTERM handlers that wake `w`, until `restore`.
pub const Signals = struct {
    old_int: posix.Sigaction = undefined,
    old_term: posix.Sigaction = undefined,

    pub fn install(w: Wake) Signals {
        var s: Signals = .{};
        target.store(w.fds[1], .release);
        const act: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.INT, &act, &s.old_int);
        posix.sigaction(.TERM, &act, &s.old_term);
        return s;
    }

    pub fn restore(s: *const Signals) void {
        posix.sigaction(.INT, &s.old_int, null);
        posix.sigaction(.TERM, &s.old_term, null);
        target.store(-1, .release);
    }
};
