//! A language-server client: the wire format (`proto`, `frame`), a process and its pipes (`transport`, polled, no threads), the
//! protocol as a state machine (`session`), and the two joined (`client`). A module of its own with no editor types in it:
//! the editor's runtime connects it to buffers.
pub const proto = @import("proto.zig");
const rpc = @import("rpc");
pub const frame = rpc.frame;
pub const program = rpc.program;
pub const Transport = rpc.Transport;
pub const Session = @import("session.zig").Session;
pub const Client = @import("client.zig").Client;
pub const Encoding = @import("session.zig").Encoding;
pub const State = @import("session.zig").State;
pub const Features = @import("session.zig").Features;
pub const Diagnostic = @import("session.zig").Diagnostic;
pub const Published = @import("session.zig").Published;
pub const Completion = @import("session.zig").Completion;
pub const CompletionItem = @import("session.zig").CompletionItem;
pub const Hover = @import("session.zig").Hover;
pub const Place = @import("session.zig").Place;
pub const Definition = @import("session.zig").Definition;
pub const TextEdit = @import("session.zig").TextEdit;
pub const FileEdits = @import("session.zig").FileEdits;
pub const EditReply = @import("session.zig").EditReply;
pub const CodeAction = @import("session.zig").CodeAction;
pub const CodeActionReply = @import("session.zig").CodeActionReply;

test {
    _ = @import("proto.zig");
    _ = @import("session.zig");
    _ = @import("session_completion_test.zig");
    _ = @import("session_navigation_test.zig");
    _ = @import("session_edits_test.zig");
}
