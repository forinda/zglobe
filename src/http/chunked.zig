//! `Transfer-Encoding: chunked` request bodies, decoded as bytes arrive.
//!
//! Strict, since a lenient chunk parser is how requests get smuggled: sizes
//! are 1 to 16 hex digits with no sign, space or `0x`; every line ends in
//! CRLF, never a bare LF or CR; chunk extensions (`;name=value`) and
//! trailers are read and dropped. A size line or the trailers past their
//! limits are an error, and so is a body past `max_body`.

const std = @import("std");

/// Longest chunk-size line, extensions included, CRLF excluded.
pub const max_size_line = 256;
/// Most trailer bytes after the last chunk.
pub const max_trailers = 4096;

pub const Error = error{ BadChunk, BodyTooLarge, OutOfMemory };

pub const Decoder = struct {
    max_body: usize,
    state: State = .size,
    /// Bytes left in the current chunk's data, or digits seen in its size.
    remaining: u64 = 0,
    digits: usize = 0,
    /// Bytes of the current size line, or of the trailers.
    line: usize = 0,

    const State = enum { size, ext, size_lf, data, data_cr, data_lf, trailer_start, trailer, trailer_lf, end_lf, done };

    pub fn done(d: *const Decoder) bool {
        return d.state == .done;
    }

    /// Decode what `input` holds, appending data to `body`. Returns how many
    /// bytes were used: all of them, unless the body ended inside `input`,
    /// in which case the rest belongs to the next request.
    pub fn feed(d: *Decoder, arena: std.mem.Allocator, body: *std.ArrayList(u8), input: []const u8) Error!usize {
        var i: usize = 0;
        while (i < input.len and d.state != .done) {
            const c = input[i];
            switch (d.state) {
                .data => {
                    const n: usize = @intCast(@min(d.remaining, input.len - i));
                    try body.appendSlice(arena, input[i..][0..n]);
                    d.remaining -= n;
                    i += n;
                    if (d.remaining == 0) d.state = .data_cr;
                    continue;
                },
                .size => if (hexValue(c)) |v| {
                    if (d.digits == 16) return error.BadChunk;
                    d.digits += 1;
                    d.remaining = d.remaining * 16 + v;
                    try d.countLine(max_size_line);
                } else if (d.digits == 0) {
                    return error.BadChunk;
                } else if (c == ';') {
                    d.state = .ext;
                    try d.countLine(max_size_line);
                } else if (c == '\r') {
                    try d.endSize(body.items.len);
                } else return error.BadChunk,
                .ext => if (c == '\r') {
                    try d.endSize(body.items.len);
                } else if ((c < 0x20 and c != '\t') or c == 0x7f) {
                    return error.BadChunk;
                } else try d.countLine(max_size_line),
                .size_lf => {
                    if (c != '\n') return error.BadChunk;
                    d.state = if (d.remaining == 0) .trailer_start else .data;
                    d.digits = 0;
                    d.line = 0;
                },
                .data_cr => {
                    if (c != '\r') return error.BadChunk;
                    d.state = .data_lf;
                },
                .data_lf => {
                    if (c != '\n') return error.BadChunk;
                    d.state = .size;
                },
                .trailer_start => if (c == '\r') {
                    d.state = .end_lf;
                } else {
                    try d.trailerByte(c);
                    d.state = .trailer;
                },
                .trailer => if (c == '\r') {
                    d.state = .trailer_lf;
                } else try d.trailerByte(c),
                .trailer_lf => {
                    if (c != '\n') return error.BadChunk;
                    d.state = .trailer_start;
                },
                .end_lf => {
                    if (c != '\n') return error.BadChunk;
                    d.state = .done;
                },
                .done => unreachable,
            }
            i += 1;
        }
        return i;
    }

    fn countLine(d: *Decoder, max: usize) error{BadChunk}!void {
        d.line += 1;
        if (d.line > max) return error.BadChunk;
    }

    fn trailerByte(d: *Decoder, c: u8) error{BadChunk}!void {
        if (c == '\n' or (c < 0x20 and c != '\t') or c == 0x7f) return error.BadChunk;
        d.line += 1;
        if (d.line > max_trailers) return error.BadChunk;
    }

    fn endSize(d: *Decoder, have: usize) error{BodyTooLarge}!void {
        if (d.remaining > d.max_body - have) return error.BodyTooLarge;
        d.state = .size_lf;
    }
};

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}
