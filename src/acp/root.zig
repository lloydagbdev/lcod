//! An Agent Client Protocol client: the protocol as a state machine (`session`, no I/O, no editor types) and the same joined to a process on
//! pipes (`client`). A module of its own, shaped like `lsp`: the editor's runtime connects it to buffers, and nothing here knows an editor.
//! The seam to an agent is the protocol: any program that speaks ACP on its stdio is an agent, and none is named in this module.
pub const session = @import("session.zig");
pub const Session = session.Session;
pub const Client = @import("client.zig").Client;
pub const Event = session.Event;
pub const Options = session.Options;

test {
    _ = @import("session.zig");
    _ = @import("session_test.zig");
    _ = @import("client_test.zig");
}
