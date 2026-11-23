//! A debug-adapter client: the launch configuration (`launch`), and the protocol as a state machine (`session`). A module of its own with
//! no editor types in it; the editor's runtime connects it to buffers. The framing and the process are `rpc`.
pub const launch = @import("launch.zig");
/// `rpc.zon_guard`, for the editor's own `.zon` readers (the settings file), which reach `rpc` through this module.
pub const zon_guard = @import("rpc").zon_guard;
pub const Client = @import("client.zig").Client;
pub const Session = @import("session.zig").Session;
pub const BreakpointSpec = @import("session.zig").BreakpointSpec;
pub const State = @import("session.zig").State;
pub const Location = @import("session.zig").Location;
pub const Launch = @import("session.zig").Launch;

test {
    _ = @import("launch.zig");
    _ = @import("session.zig");
    _ = @import("client.zig");
}
