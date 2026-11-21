//! The listener's host code: what a program that is not the user (an agent, a script, a second interface) may ask of a running editor, over the protocol. It is shared by both
//! interfaces and knows neither: it depends on `editor` (through `Runtime` only; `tests/seam_check.zig` checks it) and `protocol` (the MessagePack reader and writer).
//! The sockets, the discovery file and the loop that polls them are the host's.
pub const Hub = @import("hub.zig").Hub;
pub const Peer = @import("hub.zig").Peer;
pub const Session = @import("hub.zig").Session;
pub const SessionKind = @import("hub.zig").SessionKind;
pub const Event = @import("hub.zig").Event;
pub const EventKind = @import("hub.zig").EventKind;
pub const hub = @import("hub.zig");
pub const ops = @import("ops.zig");
pub const proposals = @import("proposals.zig");
pub const access = @import("access.zig");
pub const conn = @import("conn.zig");
pub const Connection = conn.Connection;
pub const transport = @import("transport.zig");
pub const Transport = transport.Transport;
pub const Outcome = ops.Outcome;
pub const answer = ops.answer;

test {
    _ = @import("ops_test.zig");
    _ = @import("proposals_test.zig");
    _ = @import("conn_test.zig");
    _ = @import("transport_test.zig");
}
