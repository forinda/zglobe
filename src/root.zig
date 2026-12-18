//! Z Globe: a Laravel-style web framework for Zig. Nothing is built yet:
//! the plan is in README.md. This module is where it will grow, one
//! small piece at a time.

/// The framework's version.
pub const version = "0.0.1";

test "the module builds" {
    try @import("std").testing.expectEqualStrings("0.0.1", version);
}
