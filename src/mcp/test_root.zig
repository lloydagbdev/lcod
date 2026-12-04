//! The root of the adapter's tests: its own (`main.zig` pulls them in) and the ones that run against a real editor runtime and transport, which need `editor` and `listen`.
test {
    _ = @import("main.zig");
    _ = @import("e2e_test.zig");
}
