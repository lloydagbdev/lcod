//! Copied from the author's fgn exploration (`fgn/protocol`, 2026-11) and now maintained here; `docs/PROTOCOL.md` describes it.
//!
//! `protocol`: the typed messages between the Desktop and its tools, and the codecs that carry them.
//!
//! This module imports only `std`. It does not know `gfx`: the keys are spelled like `gfx.Key` so a
//! bridge maps them by name, and a picture is data that a thin grid layer draws.
//!
//! The vocabulary that crosses the wire is flat: `protocol.Message`, `protocol.Input`, `protocol.Picture`, …
//! The codec and transport seams (`protocol.codec`, `protocol.msgpack`, `protocol.wire`, `protocol.tcodec`, …)
//! and the machinery built on messages (`protocol.screen`, `protocol.sender`) keep their namespaces, because
//! they are separate layers rather than message vocabulary.
const message = @import("message.zig");
const input = @import("input.zig");
const frame = @import("frame.zig");
const screen_mod = @import("screen.zig");
const sender_mod = @import("sender.zig");
const width_mod = @import("width.zig");

// ---- core messages ----

/// The protocol version; the first `hello` says it.
pub const version = message.version;
/// Whether a peer's `proto` is one this code speaks (the same version, today).
pub const speaks = message.speaks;
/// The address of one conversation on a connection, carried by the frame header.
pub const Channel = message.Channel;
/// Channel 0: the process on the other end itself.
pub const own_channel = message.own_channel;
/// The wire encoding of the rest of a conversation: MessagePack or the local `wire` codec.
pub const Codec = message.Codec;
/// A request id chosen by the host; the reply carries the same one.
pub const Id = message.Id;
/// One of a tool's surfaces: a pane or view.
pub const SurfaceId = message.SurfaceId;
/// The host's first message: version, codecs and optional features.
pub const Hello = message.Hello;
/// What a tool can do: grid, surfaces, files, children, objects, capabilities.
pub const Caps = message.Caps;
/// How many of a tool there can be.
pub const Units = message.Units;
/// What paths and extensions a tool opens.
pub const Accepts = message.Accepts;
/// A preferred surface size in cells; 0 means no limit.
pub const Hint = message.Hint;
/// Where a surface lives: a tile or a dock.
pub const Placement = message.Placement;
/// How many surfaces of one kind may exist.
pub const KindLimit = message.KindLimit;
/// A kind of surface a service can start.
pub const SurfaceKind = message.SurfaceKind;
/// A thing a service holds that one or more views show.
pub const ObjectInfo = message.ObjectInfo;
/// An object is gone: the last word about its key.
pub const ObjectEnd = message.ObjectEnd;
/// One of a tool's surfaces as its hello reply lists it.
pub const SurfaceInfo = message.SurfaceInfo;
/// A suggested arrangement tree of surfaces and groups.
pub const Node = message.Node;
/// A named suggested arrangement of surfaces.
pub const Layout = message.Layout;
/// The tool's answer to `hello`: identity, capabilities and layout hints.
pub const HelloReply = message.HelloReply;
/// Per-request surface size, time and the newest picture the host holds.
pub const Look = message.Look;
/// A request for a picture, optionally carrying what the player did.
pub const View = message.View;
/// A tool-specific op with an opaque encoded payload.
pub const Ext = message.Ext;
/// Give a surface its grid size; the reply is its first whole picture.
pub const Attach = message.Attach;
/// Say whether a surface has keyboard focus.
pub const Focus = message.Focus;
/// The nonzero channel of a child.
pub const ChildId = message.ChildId;
/// The longest `ChildEnd.text` a decoder accepts.
pub const max_child_text = message.max_child_text;
/// Where a child is in its life: starting, running, ending, ended.
pub const ChildState = message.ChildState;
/// Why a child ended: stopped, exited, trapped, killed, quota or failed.
pub const EndReason = message.EndReason;
/// What a service says about one child.
pub const ChildInfo = message.ChildInfo;
/// A child is over: reason, exit code and a bounded output tail.
pub const ChildEnd = message.ChildEnd;
/// Ask a service to run something.
pub const StartChild = message.StartChild;
/// A capability request routed by the host.
pub const Call = message.Call;
/// Ask a capability to send its news to the caller.
pub const Subscribe = message.Subscribe;
/// A provider's news for the subscribers of a capability.
pub const Publish = message.Publish;
/// The payload of a request: hello, view, call, objects, and the other operations.
pub const Body = message.Body;
/// A request with its id and body.
pub const Request = message.Request;
/// The fixed vocabulary of failed requests.
pub const ErrorCode = message.ErrorCode;
/// A failed result: code plus text for a log or a person.
pub const Error = message.Error;
/// A picture of one surface, in a reply or an unsolicited event.
pub const SurfacePicture = message.SurfacePicture;
/// A successful result, by kind: hello, picture, children, objects, and so on.
pub const Ok = message.Ok;
/// A result: success or error.
pub const Result = message.Result;
/// A tool's answer to a request, carrying the request id.
pub const Reply = message.Reply;
/// A surface title event.
pub const Title = message.Title;
/// "Show this path", with an optional chooser request.
pub const Open = message.Open;
/// A push from a tool with no request id.
pub const Event = message.Event;
/// Anything that crosses the seam: request, reply or event.
pub const Message = message.Message;

// ---- input ----

/// A keyboard key, named by its US-QWERTY position.
pub const Key = input.Key;
/// Modifier keys held during an event.
pub const Mods = input.Mods;
/// Press, repeat or release.
pub const Action = input.Action;
/// A key press with its modifiers and action.
pub const KeyPress = input.KeyPress;
/// Committed text and whether it came from a key.
pub const Text = input.Text;
/// A mouse button.
pub const Button = input.Button;
/// A click, drag or release phase.
pub const Phase = input.Phase;
/// A click at a grid cell.
pub const Click = input.Click;
/// What the player did: keys, text, clicks, focus and close.
pub const Input = input.Input;

// ---- pictures ----

/// A class number in a picture.
pub const Class = frame.Class;
/// The default class, 0.
pub const plain = frame.plain;
/// A stretch of text in one class, optionally at a column.
pub const Run = frame.Run;
/// A list of runs.
pub const Row = frame.Row;
/// A 24-bit RGB colour.
pub const Rgb = frame.Rgb;
/// A class name and an optional look that overrides the theme.
pub const ClassDef = frame.ClassDef;
/// The cursor shape: bar, block or underline.
pub const Shape = frame.Shape;
/// The cursor position and shape.
pub const Cursor = frame.Cursor;
/// A generic "set a value or clear it" patch field.
pub const Change = frame.Change;
/// A whole picture of a surface.
pub const Whole = frame.Whole;
/// One changed row in a patch.
pub const RowPatch = frame.RowPatch;
/// A patch against a previous picture.
pub const Patch = frame.Patch;
/// A picture: whole or a patch.
pub const Picture = frame.Picture;

// ---- separate seams ----

/// The host's copy of a surface's picture: `screen.Screen`, and `screen.Applied` for what applying did.
pub const screen = screen_mod;
/// A presenter-side sender that numbers classes and diffes pictures: `sender.Sender`, `sender.max_rows`,
/// `sender.max_classes`.
pub const sender = sender_mod;
/// How many cells a glyph takes: the one rule for a picture's columns.
pub const width = width_mod;
/// What a presenter produces: a frame in terms of class names, before numbering and diffing.
pub const draft = @import("draft.zig");
/// MessagePack values: a writer, a cursor and the framing helpers.
pub const msgpack = @import("msgpack.zig");
/// The codec seam: negotiate, encode and decode framed messages.
pub const codec = @import("codec.zig");
/// The bounded memory a decoder builds a message in.
pub const scratch = @import("scratch.zig");
/// The table of a connection's channels and their ordering rules.
pub const channels = @import("channels.zig");
/// Reads bytes and yields typed messages in a caller-provided buffer.
pub const reader = @import("reader.zig");
/// A binary codec derived from Zig types, used by `wire` for non-picture messages.
pub const tcodec = @import("tcodec.zig");
/// The conformance conversations, as typed values (`conformance.conversations`).
pub const conformance = @import("conformance.zig");
/// The conformance conversations rendered as JSON for other languages (`corpus.render`).
pub const corpus = @import("corpus.zig");
/// The local wire codec: pictures as columns, other messages by `tcodec`.
pub const wire = @import("wire.zig");

/// The loop of a service program on stdin and stdout.
pub const service = @import("service.zig");

test {
    // A test in a file nothing names is never collected: name every file here.
    _ = @import("input.zig");
    _ = @import("frame.zig");
    _ = @import("message.zig");
    _ = @import("draft.zig");
    _ = @import("sender.zig");
    _ = @import("screen.zig");
    _ = @import("msgpack.zig");
    _ = @import("codec.zig");
    _ = @import("scratch.zig");
    _ = @import("channels.zig");
    _ = @import("reader.zig");
    _ = @import("tcodec.zig");
    _ = @import("wire.zig");
    _ = @import("msgpack_codec.zig");
    _ = @import("codec_test.zig");
    _ = @import("sync_test.zig");
    _ = @import("conformance.zig");
    _ = @import("corpus.zig");
    _ = @import("service.zig");
}
