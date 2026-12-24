//! Rule types for common text formats: `Email`, `Url`, `Uuid`. Each is
//! checked by a strict, small grammar, not a regex: what passes is well
//! formed, though not every address the RFCs allow passes. It is still
//! text from a client: escape it wherever it is rendered.

const std = @import("std");
const rules = @import("rules.zig");

/// `local@domain.tld`: at most 254 bytes; a local part of 1 to 64 of
/// `A-Z a-z 0-9 . ! # $ % & ' * + / = ? ^ _ ` { | } ~ -` with no leading,
/// trailing or double dot; a domain of at least two labels. No quoted
/// local parts, comments or IP literals.
pub const Email = rules.Rule([]const u8, checkEmail);

fn checkEmail(s: []const u8) ?[]const u8 {
    const bad = "is not an email address";
    if (s.len > 254) return bad;
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return bad;
    const local = s[0..at];
    const domain = s[at + 1 ..];
    if (local.len == 0 or local.len > 64) return bad;
    if (local[0] == '.' or local[local.len - 1] == '.' or std.mem.indexOf(u8, local, "..") != null) return bad;
    for (local) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) == null) return bad;
    if (std.mem.indexOfScalar(u8, domain, '.') == null or !isHostname(domain)) return bad;
    return null;
}

/// Labels of 1 to 63 letters, digits and inner hyphens, at most 253 bytes.
fn isHostname(s: []const u8) bool {
    if (s.len == 0 or s.len > 253) return false;
    var labels = std.mem.splitScalar(u8, s, '.');
    while (labels.next()) |l| {
        if (l.len == 0 or l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

pub const UrlRules = struct {
    /// Schemes allowed, compared case-insensitively. The default keeps out
    /// `javascript:`, `data:` and `file:`.
    schemes: []const []const u8 = &.{ "http", "https" },
    max: usize = 2048,
    /// Allow `user:password@` before the host. Off by default: it is how
    /// a link shows one host and goes to another (`https://bank.com@evil.com`).
    userinfo: bool = false,
};

/// An absolute URL with a scheme from `schemes` and a host that is a
/// hostname, an IPv4 address or a bracketed IPv6 address. Only characters
/// RFC 3986 allows in a URI: anything else (spaces, `\`, `"`, `<`, `>`,
/// `^`, `` ` ``, `{`, `|`, `}`, non-ASCII) must be percent-encoded, so no two
/// URL parsers read it differently. No userinfo unless `userinfo` is set.
pub fn Url(comptime r: UrlRules) type {
    return rules.Ruled([]const u8, r, struct {
        fn check(s: []const u8) ?[]const u8 {
            if (s.len > r.max) return "is too long";
            for (s) |c| if (!isUriChar(c)) return "is not a URL";
            const uri = std.Uri.parse(s) catch return "is not a URL";
            for (r.schemes) |scheme| {
                if (std.ascii.eqlIgnoreCase(uri.scheme, scheme)) break;
            } else return "has a scheme that is not allowed";
            if (uri.user != null or uri.password != null) {
                if (!r.userinfo) return "has a user name, which is not allowed";
            }
            const host = switch (uri.host orelse return "is not a URL") {
                .raw, .percent_encoded => |h| h,
            };
            if (!isHostname(host) and !isIpv6Literal(host)) return "is not a URL";
            return null;
        }
    }.check);
}

/// Unreserved, reserved and `%`: the characters RFC 3986 allows in a URI.
fn isUriChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~:/?#[]@!$&'()*+,;=%", c) != null;
}

/// `[` hex digits, `:` and `.` (an embedded IPv4) `]`, as std.Uri keeps it.
fn isIpv6Literal(h: []const u8) bool {
    if (h.len < 4 or h[0] != '[' or h[h.len - 1] != ']') return false;
    for (h[1 .. h.len - 1]) |c| if (!std.ascii.isHex(c) and c != ':' and c != '.') return false;
    return std.mem.indexOfScalar(u8, h, ':') != null;
}

/// `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` in hex, either case, any version.
pub const Uuid = rules.Rule([]const u8, checkUuid);

fn checkUuid(s: []const u8) ?[]const u8 {
    if (s.len != 36) return "is not a UUID";
    for (s, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return "is not a UUID",
        else => if (!std.ascii.isHex(c)) return "is not a UUID",
    };
    return null;
}
