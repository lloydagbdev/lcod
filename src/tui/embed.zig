//! `fugon --embed`: the terminal editor with no terminal, speaking the protocol (`docs/PROTOCOL.md`, `docs/EMBED.md`) on stdin and stdout.
//!
//! This is the host level: the client sends what the user did (`view` requests with a key, text, click or scroll, and the size) and gets the
//! screen back as a picture, rows of classed runs. It is the same editor as the terminal's: the events go through `main.State.handle`, the
//! screen is painted by `main.draw` into the `vaxis.Screen` of a `vaxis.Vaxis` that was never given a tty, and the cells of that screen become
//! the picture. Nothing here knows how to edit.
//!
//! What the client says about its terminal (what a real terminal answers to OSC 10 and 11) arrives as the `ext` op `terminal`, a map with
//! `fg` and `bg` as `0xRRGGBB`; the editor then derives its chrome from them exactly as it does from a terminal's answer. Until it comes the chrome
//! is plain (reverse video), as in a terminal that does not answer.
const std = @import("std");
const protocol = @import("protocol");
const editor = @import("editor");
const keymap = @import("keymap");
const vaxis = @import("vaxis");
const tui = @import("main.zig");

/// The service `protocol.service.run` drives: one editor, one surface (0), the grid the client attached.
pub const Service = struct {
    /// What messages are written in now; `hello` sets it.
    codec: protocol.Codec = .msgpack,

    /// An editor with `files` opened (relative to `root`), not attached to any size yet. The service lives at the address it is created
    /// at: the editor's state points into it.
    pub fn create(gpa: std.mem.Allocator, io: std.Io, root: []const u8, files: []const []const u8) !*Service {
        _ = .{ gpa, io, root, files };
        @panic("TODO");
    }

    pub fn destroy(self: *Service) void {
        _ = self;
        @panic("TODO");
    }

    /// One message from the client: answers it into `out`. `hello`, `open`, `close`, `focus`, `attach` (the size; the reply is the first picture,
    /// whole), `detach`, `view` (apply the input, then the picture; `look.rows` and `look.cols` resize; `look.have` says what the client holds),
    /// and `ext` with the op `terminal`. Everything else is `unsupported`; a `view` of a surface that is not attached is `bad_request`.
    pub fn handle(self: *Service, channel: protocol.Channel, m: protocol.Message, out: *protocol.msgpack.Writer) !void {
        _ = .{ self, channel, m, out };
        @panic("TODO");
    }

    pub fn unreadable(self: *Service, channel: protocol.Channel, id: ?protocol.Id, _: protocol.codec.DecodeError, out: *protocol.msgpack.Writer) !void {
        _ = self;
        _ = channel;
        _ = id;
        _ = out;
        @panic("TODO");
    }

    /// The clock's turn: polls the editor (files, language servers, parsing) and, when something changed that the client has not been shown, pushes a
    /// `frame` event with the picture. The result is how long until the next turn (while the editor is busy), or null.
    pub fn tick(self: *Service, now_ms: u64, out: *protocol.msgpack.Writer) !?u32 {
        _ = .{ self, now_ms, out };
        @panic("TODO");
    }

    pub fn nextWake(self: *const Service) ?u32 {
        _ = self;
        @panic("TODO");
    }
};

/// `fugon --embed [files]`: runs the service on stdin and stdout until the client closes stdin.
pub fn run(init: std.process.Init, files: []const []const u8) !void {
    _ = .{ init, files };
    @panic("TODO");
}

test {
    _ = @import("embed_test.zig");
}
