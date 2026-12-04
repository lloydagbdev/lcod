//! What a language server, a debug adapter and an agent have in common: they are programs we start, that speak JSON messages over their
//! standard input and output, framed with a `Content-Length` header (language server, debug adapter) or one per line (an agent speaking the
//! Agent Client Protocol; its session says which with `pub const framing`). The framing (`frame`), the process and its pipes, polled and never
//! blocking (`Transport`), and whether a program can be started at all (`program`). The protocols are `lsp`, `dap` and `acp`. Ported from the
//! author's fcod.
pub const frame = @import("frame.zig");
/// Small helpers over `std.json.Value` for reading protocol messages.
pub const json = @import("json.zig");
pub const program = @import("program.zig");
/// A check to make before a `.zon` text goes to `std.zon`, whose parser overflows the stack on deep nesting.
pub const zon_guard = @import("zon_guard.zig");
pub const Transport = @import("transport.zig").Transport;
/// The client both protocols share: a transport and a session, joined.
pub const Client = @import("client.zig").Client;

test {
    _ = @import("frame.zig");
    _ = @import("program.zig");
    _ = @import("zon_guard.zig");
    _ = @import("transport.zig");
    _ = @import("client.zig");
}
