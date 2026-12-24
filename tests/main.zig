//! Every test, run against `zglobe` as an app would import it.

test {
    _ = @import("config_test.zig");
    _ = @import("cors_test.zig");
    _ = @import("http_test.zig");
    _ = @import("middleware_test.zig");
    _ = @import("router_test.zig");
    _ = @import("schema_rules_test.zig");
    _ = @import("schema_test.zig");
    _ = @import("server_test.zig");
    _ = @import("testing_test.zig");
}
