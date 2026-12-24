//! `.env` files: `KEY=VALUE` lines, `#` comments and blank lines, an
//! optional `export ` before the key, and values optionally in matching
//! `"` or `'` quotes (taken as written: no escapes, no expansion). An
//! unquoted value ends at ` #`.

const std = @import("std");

pub const Entry = struct { key: []const u8, value: []const u8 };

pub const Parsed = union(enum) {
    ok: []const Entry,
    /// The 1-based number of the first line that is not `KEY=VALUE`.
    bad_line: usize,
};

pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        var line = std.mem.trim(u8, std.mem.trimEnd(u8, raw, "\r"), " \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export ")) line = std.mem.trimStart(u8, line["export ".len..], " \t");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return .{ .bad_line = n };
        const key = std.mem.trimEnd(u8, line[0..eq], " \t");
        if (key.len == 0) return .{ .bad_line = n };
        for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return .{ .bad_line = n };
        const value = unquote(std.mem.trimStart(u8, line[eq + 1 ..], " \t")) orelse return .{ .bad_line = n };
        try entries.append(arena, .{ .key = key, .value = value });
    }
    return .{ .ok = entries.items };
}

/// The value without its quotes, or up to ` #` when unquoted. Null for an
/// unclosed quote or text after the closing one.
fn unquote(v: []const u8) ?[]const u8 {
    if (v.len > 0 and (v[0] == '"' or v[0] == '\'')) {
        const close = std.mem.indexOfScalarPos(u8, v, 1, v[0]) orelse return null;
        const rest = std.mem.trim(u8, v[close + 1 ..], " \t");
        if (rest.len > 0 and rest[0] != '#') return null;
        return v[1..close];
    }
    const comment = std.mem.indexOf(u8, v, " #") orelse std.mem.indexOf(u8, v, "\t#");
    return std.mem.trimEnd(u8, if (comment) |c| v[0..c] else v, " \t");
}
