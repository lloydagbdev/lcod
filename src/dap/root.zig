//! A debug-adapter client: the launch configuration (`launch`), and the protocol as a state machine (`session`). A module of its own with
//! no editor types in it; the editor's runtime connects it to buffers. The framing and the process are `rpc`.
pub const launch = @import("launch.zig");

test {
    _ = @import("launch.zig");
}
