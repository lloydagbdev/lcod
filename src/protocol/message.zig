//! The conversation between Desktop (the host) and a tool, as typed messages. Tools, hosts and presenters see
//! only these, never JSON or bytes; a codec (`codec.zig`) turns them into bytes and back and nothing above it
//! knows which one.
//!
//! Three kinds cross the seam:
//! - a `Request` from the host, which has an `id` the host chose;
//! - a `Reply` from the tool, which carries the `id` of the request it answers: the result, or an error;
//! - an `Event` from the tool, a push with no `id`: it can arrive at any time, including between a request
//!   and its reply. The order on the wire is the order of meaning: an event caused by a request comes after
//!   that request's reply.
//!
//! The first message of a connection is always a `hello`, in MessagePack, and it names the codec for
//! everything after it.
//!
//! **Lifetimes** are as in `frame.zig`: every slice is a borrow of the buffer a message was decoded from, or
//! of storage the caller gave the decoder.
const frame = @import("frame.zig");
const input = @import("input.zig");

/// The protocol's version. The first message says it; a tool or a host that does not speak it refuses.
/// 2: every frame carries a channel in its header (`codec.header_len`); version 1 had only a length.
/// 3: a surface's placement is `tile` or `dock`; the `either` of version 2 is gone.
pub const version: u16 = 3;

/// Whether this code can talk to a peer that said `peer` in its `hello` or its reply. Today only the same version can:
/// nothing is negotiated down. Both ends ask this before anything else, so the rule lives in one place.
pub fn speaks(peer: u16) bool {
    return peer == version;
}

/// The address of one conversation on a connection, carried by the frame header and never by a message: a
/// message is the same whether it travels on channel 0 or on a child's (docs/design/services.md, section
/// 4.1).
pub const Channel = u32;

/// Channel 0 is the process on the other end itself. The only channel a tool that hosts no children ever
/// uses; the others belong to the children of a service host, which this version of the code does not have
/// yet.
pub const own_channel: Channel = 0;

/// What the rest of the conversation is written in. `hello` itself is always `msgpack`.
pub const Codec = enum { msgpack };

/// The host chooses it per request; the reply carries the same one.
pub const Id = u32;

/// One of the tool's pictures (a pane each): an index into the `surfaces` the tool listed in its hello reply.
/// A tool that lists none has one anonymous surface, 0, and nothing about surfaces changes for it.
pub const SurfaceId = u16;

// ---- hello ----

/// The first message of a connection, sent by the host: the protocol version, the caller's name for a log,
/// the codec, and which of the optional features (channels, capability routing) it understands.
pub const Hello = struct {
    proto: u16 = version,
    /// Who is asking, for a log. Borrowed.
    client: []const u8 = "",
    /// The codecs the host can speak, best first. The service answers with the first of them it can speak too
    /// (`codec.negotiate`), in `HelloReply.codec`; when there is no other, `msgpack`, the codec every peer can
    /// do and the only one this version has. The field stays a list so a later version can add one.
    codecs: []const Codec = &.{.msgpack},
    /// "I understand channels": a service sends nothing on a nonzero channel unless the host said so here.
    /// Only a connection to a service that hosts children has any use for it.
    channels: bool = false,
    /// "I route capabilities": the host answers `call` and `subscribe` requests and delivers `publish`
    /// events. A tool sends them only to a host that said so here, so a host that routes nothing is never
    /// sent a request it does not expect.
    capabilities: bool = false,
};

/// What a tool can do. A service with nothing to offer (no `grid`, no `children`, no `provides`: see
/// `HelloReply.offers`) is refused by the host; one with only `provides` is a headless service, which has no
/// picture and needs none.
pub const Caps = struct {
    /// Shows itself as a picture of rows of runs.
    grid: bool = false,
    /// Has several surfaces; `HelloReply.surfaces` lists them.
    surfaces: bool = false,
    /// Reports unsaved work.
    dirty: bool = false,
    /// Takes files: answers `open_file`.
    open_file: bool = false,
    /// Keeps recovery copies of unsaved work.
    recovery: bool = false,
    /// Hosts children: answers `children`, `start_child` and `stop_child` on channel 0 and speaks on their
    /// channels.
    children: bool = false,
    /// Lists the things it holds apart from what shows them (buffers, documents): answers `objects` and says
    /// `object_added`, `object_changed` and `object_ended` on channel 0. A thing and its views are not the
    /// same: two children may show one object.
    objects: bool = false,
};

/// How many of a tool there can be, for the tool manager.
pub const Units = struct {
    /// What one is called ("buffer", "repository").
    noun: []const u8 = "",
    contents: Many = .one,
    instances: Many = .one,

    /// Whether there can be one of these or several.
    pub const Many = enum { one, many };
};

/// What a tool opens, for the host routing `open_file`: whether it takes paths at all, whether it takes
/// directories, and which extensions.
pub const Accepts = struct {
    paths: bool = false,
    /// Takes a directory too: a directory is offered only to a tool that says so (a file manager, an editor
    /// that opens a project).
    dirs: bool = false,
    /// File extensions it opens (without the dot); none listed means any.
    extensions: []const []const u8 = &.{},
};

/// A hint for the host's splitter, in cells; 0 is no limit.
pub const Hint = struct { rows: u16 = 0, cols: u16 = 0 };

/// Where a surface lives: in a tile among the others, or in a dock (a bar fixed against an edge of the window, like a
/// file tree). A host puts a `dock` surface only in dock panes and a `tile` surface only in tiles; there is no
/// "either". (Version 2 had `either`, which a reader of version 3 takes as `tile`.)
pub const Placement = enum { tile, dock };

/// How many surfaces of one kind a service lets exist: the service owns this decision, the Desktop's table
/// may only lower it.
pub const KindLimit = enum {
    /// A second request for one focuses the one that exists.
    one,
    /// As many as `SurfaceKind.max` allows (0: no limit of its own).
    many,
    /// One for each surface that asks (a picker for the view that wants it).
    per_view,
};

/// A kind of surface a service can start (`start_child` names it in `source`): what a person sees in a "new"
/// menu.
pub const SurfaceKind = struct {
    /// What `start_child.source` says to make one ("buffer"). Stable.
    name: []const u8,
    /// What a person reads in a menu; the name when empty.
    label: []const u8 = "",
    limit: KindLimit = .many,
    /// With `many`: the most there can be; 0 means the service sets no bound of its own.
    max: u16 = 0,
};

/// A thing a service holds that is shown by zero or more views (children): a buffer, a document. Its key is
/// stable for layouts.
pub const ObjectInfo = struct {
    /// Unique within the service, stable across a restart of the Desktop (a file's path, `untitled-3`).
    /// Borrowed.
    key: []const u8,
    /// What a person calls it.
    name: []const u8 = "",
    /// What it is ("buffer"): for display.
    kind: []const u8 = "",
    /// It holds work that is not saved.
    dirty: bool = false,
    /// The children that show it now.
    views: []const ChildId = &.{},
};

/// An object is gone: the last thing said about its key.
pub const ObjectEnd = struct {
    key: []const u8,
};

/// One of a tool's surfaces as its hello reply lists it: name, placement, title and size hints.
pub const SurfaceInfo = struct {
    /// A stable name (`backlog`), for logs and layouts.
    name: []const u8,
    /// Where it is shown: a `dock` surface only in a dock pane, a `tile` surface only in a tile.
    placement: Placement = .tile,
    title: []const u8 = "",
    min: Hint = .{},
    max: Hint = .{},
};

/// A suggested arrangement: a list of surfaces is side by side, and a group inside it is one above the other
/// (and a group in that, side by side again). The host decides; it may take another layout, or arrange the
/// surfaces itself.
pub const Node = union(enum) {
    surface: SurfaceId,
    group: []const Node,
};

/// A named suggested arrangement of surfaces, offered in `HelloReply.layouts`; the host may take another.
pub const Layout = struct {
    name: []const u8,
    nodes: []const Node,
};

/// The tool's answer to `hello`: what it is, what it can do, how it wants to be shown, and what it provides.
pub const HelloReply = struct {
    proto: u16 = version,
    /// The program's name and version, for a log.
    server: []const u8 = "",
    /// A name for a pane or a title.
    tool: []const u8,
    caps: Caps = .{},
    units: Units = .{},
    accepts: Accepts = .{},
    /// The codec the rest is in: what the host asked for, or `msgpack` if the tool has no other.
    codec: Codec = .msgpack,
    surfaces: []const SurfaceInfo = &.{},
    /// The kinds of surface a person may ask it to start, with how many of each it allows (`start_child` with
    /// the kind's name).
    kinds: []const SurfaceKind = &.{},
    layouts: []const Layout = &.{},
    /// An index into `layouts`.
    default_layout: ?u16 = null,
    /// The capabilities it offers to the other tools, through the host (docs/design/services.md, section
    /// 7.2): names with a major version, like `fs.watch/1`. A host routes a `call` or a `subscribe` for one
    /// of these names to this service.
    provides: []const []const u8 = &.{},

    /// Whether the service has something to offer: it shows itself, hosts children or provides a capability.
    /// A host refuses a service for which this is false.
    pub fn offers(self: HelloReply) bool {
        return self.caps.grid or self.caps.children or self.provides.len > 0;
    }
};

// ---- requests ----

/// What every request about a surface says besides what the player did. The tool remembers the size, so a
/// request that does not say it gets the last one said.
pub const Look = struct {
    /// The grid's size in cells, said when it changes.
    rows: ?u16 = null,
    cols: ?u16 = null,
    /// A time of the request's own, for a script or a test: time is then what the script says. Without it the
    /// tool uses its own clock.
    ms: ?u64 = null,
    /// The `seq` of the newest picture the host has read, or 0 when it holds nothing and wants the whole
    /// frame. Any other value is answered with a patch against the picture the tool sent last: the stream is
    /// ordered, so a `have` that is behind means pictures are in flight, not lost. (A host that does not hold
    /// the patch's `base` refuses it and asks again with 0.)
    have: u64 = 0,
};

/// A request for a picture, which may carry what the player did.
pub const View = struct {
    surface: SurfaceId = 0,
    look: Look = .{},
    /// Null asks only for the picture (and says the size). Otherwise the picture is the answer to what the
    /// player did.
    input: ?input.Input = null,
};

/// A tool's own op, which the protocol does not know. `payload` is one encoded MessagePack value, opaque
/// here.
pub const Ext = struct {
    op: []const u8,
    payload: []const u8 = &.{},
};

/// Gives a surface its grid size in cells; the reply is that surface's first picture, whole.
pub const Attach = struct {
    surface: SurfaceId,
    rows: u16,
    cols: u16,
};

/// Says whether `surface` has the keyboard focus; at most one surface is on.
pub const Focus = struct {
    surface: SurfaceId,
    on: bool,
};

// ---- children (docs/design/services.md, section 4.2) ----

/// What a child is called on the wire: the nonzero channel its service gave it. Volatile, and allocated in
/// increasing order on a connection, so a number is never used for two children.
pub const ChildId = Channel;

/// Longest `ChildEnd.text`; a decoder refuses more, a service cuts to it.
pub const max_child_text = 4096;

/// Where a child of a service host is in its life.
pub const ChildState = enum { starting, running, ending, ended };

/// Why a child ended: asked to, exited, trapped, killed, over quota, or failed.
pub const EndReason = enum { stopped, exited, trapped, killed, quota, failed };

/// What a service says about one child: its channel, key, name, kind, state and source.
pub const ChildInfo = struct {
    child: ChildId,
    /// A stable name for layouts and persistence, unique within the service. Borrowed.
    key: []const u8,
    /// What a person calls it.
    name: []const u8 = "",
    /// "wasm", "script", "process", "remote": for display, not for trust.
    kind: []const u8 = "",
    state: ChildState = .starting,
    /// Plus one each time the service restarts the child in place; the host then says `hello` again on the
    /// channel.
    generation: u32 = 0,
    /// The child that started this one, if any: for display only (depth is one).
    parent: ?ChildId = null,
    /// What it runs, as the service names it (a path, a URL).
    source: []const u8 = "",
    /// A hash of what it runs, in hex, when the service knows one.
    hash: []const u8 = "",
};

/// A child is over: why, with an exit code or signal and a bounded tail of its output.
pub const ChildEnd = struct {
    child: ChildId,
    reason: EndReason,
    code: u32 = 0,
    /// A bounded tail of the child's stderr, or the trap's message: at most `max_child_text` bytes.
    text: []const u8 = "",
};

/// Asks a service to run something: what to run, as the service names it, and its arguments.
pub const StartChild = struct {
    /// The service's own notion of what to run (a wasm path, a script, a host).
    source: []const u8,
    args: []const []const u8 = &.{},
};

// ---- capabilities (docs/design/services.md, section 7.2) ----

/// A request for a capability, routed by the host (which is the broker of everything between tools).
/// - A tool sends it to the host: `capability` is what it wants, `op` and `payload` say what.
/// - The host forwards it to the provider, with its own request id, `from` naming the caller, and nothing
///   else changed. The answer is an `Ok.ext` (the op, and an opaque payload) or an error: `denied` when the
///   caller may not use the capability, `unavailable` when nobody provides it, answers too late or the
///   provider ended.
pub const Call = struct {
    capability: []const u8,
    op: []const u8,
    /// One encoded MessagePack value, opaque here (as `Ext.payload`).
    payload: []const u8 = &.{},
    /// Who asked, for the provider's log and its own decisions. Said by the host when it forwards; whatever a
    /// tool puts here is replaced, never believed.
    from: []const u8 = "",
};

/// "Tell me about `topic` of `capability`": events `publish` follow. An empty `topic` is every topic of the
/// capability.
pub const Subscribe = struct {
    capability: []const u8,
    topic: []const u8 = "",
};

/// A provider's news: the host delivers it to everyone subscribed to the capability and the topic.
pub const Publish = struct {
    capability: []const u8,
    topic: []const u8 = "",
    payload: []const u8 = &.{},
};

/// What a request or a reply carries, before it is given an id: one of everything that can be said.
pub const Body = union(enum) {
    hello: Hello,
    /// Starts the session; the first picture is asked for after it.
    open,
    close,
    /// The surface's first picture is its answer, whole; its stream starts afresh. A surface that is not
    /// attached is not drawn, and a view of it is refused.
    attach: Attach,
    detach: SurfaceId,
    /// True for at most one surface: the keys go there from now on, and the tool draws its cursor and
    /// highlight for it.
    focus: Focus,
    view: View,
    /// "Open this file", routed by the host to the first tool that takes paths. Answered with `file_opened`,
    /// not a picture.
    open_file: []const u8,
    ext: Ext,
    /// Channel 0 of a service that hosts children: the current list.
    children,
    /// Channel 0: "run this". Answered with `child_started`, then `child_added` follows.
    start_child: StartChild,
    /// A capability request: see `Call`. Travels both ways (tool to host, then host to provider).
    call: Call,
    /// Tool to host: see `Subscribe`. Answered `done`, or `denied` / `unavailable`.
    subscribe: Subscribe,
    unsubscribe: Subscribe,
    /// Channel 0: asks a child to end. Always obeyed; answered `done`, and `child_ended` follows.
    stop_child: ChildId,
    /// Channel 0 of a service with `Caps.objects`: the current list of its objects.
    objects,
};

/// A request with the id the host chose; the reply to it carries the same id.
pub const Request = struct {
    id: Id,
    body: Body,
};

// ---- replies ----

/// Why a request failed, as a fixed vocabulary the caller can switch on.
pub const ErrorCode = enum {
    bad_request,
    no_such_object,
    /// The request was about something that has since changed.
    stale,
    unsupported,
    unavailable,
    failed,
    /// The host does not let the caller use that: nothing was done. (Policy, not a fault.)
    denied,
};

/// A failed result: the code, and text for a log or a person.
pub const Error = struct {
    code: ErrorCode,
    text: []const u8 = "",
};

/// A picture of one surface, in a reply or in an unsolicited event.
pub const SurfacePicture = struct {
    surface: SurfaceId = 0,
    picture: frame.Picture,
};

/// A successful result: the answer a request asked for, by kind.
pub const Ok = union(enum) {
    hello: HelloReply,
    /// The session's number.
    opened: u32,
    /// Closed, detached, focused.
    done,
    picture: SurfacePicture,
    /// How many lines the file has, if it is text.
    file_opened: u32,
    ext: Ext,
    children: []const ChildInfo,
    child_started: ChildId,
    objects: []const ObjectInfo,
};

/// What a reply holds: a success or an error.
pub const Result = union(enum) {
    ok: Ok,
    err: Error,
};

/// A tool's answer to a `Request`, carrying the id of the request it answers.
pub const Reply = struct {
    id: Id,
    result: Result,
};

// ---- events ----

/// A surface's title, sent when it changes and once on attach; a pane may show it.
pub const Title = struct {
    surface: SurfaceId = 0,
    title: []const u8,
};

/// "Show this path", what a tool says when the player chose one (the file tree, a search result). The Desktop
/// picks the target: the default one, or, with `with`, it shows the chooser. A service may say it only with
/// the grant `open_file`.
pub const Open = struct {
    path: []const u8,
    /// Ask for the chooser ("open with") instead of the default target.
    with: bool = false,
};

/// Something a tool pushes with no id: a redraw, a file to open, a title, a capability's news, a child's
/// change.
pub const Event = union(enum) {
    /// A picture nobody asked for: the tool drew again because it has a clock (`wake`), or because something
    /// outside changed. A patch against the last frame it sent for that surface, and not sent at all when
    /// nothing changed.
    frame: SurfacePicture,
    /// "Show this path": the file tree sends it when a file is chosen.
    open: Open,
    /// "Give the focus to this surface."
    focus: SurfaceId,
    /// The title and badge a pane may show, said when they change and once on attach.
    title: Title,
    /// "Arrange yourself like this": an index into the layouts. The host may refuse.
    layout: u16,
    /// How many things the tool holds that are not saved (open buffers with edits, say), for this connection:
    /// said when it changes and once on attach. Only a tool with `Caps.dirty` says it; 0 means nothing would
    /// be lost. The host uses it to ask before it stops the tool, and never to decide that it may not.
    dirty: u16,
    /// A tool's own event. A host ignores what it does not know.
    ext: Ext,
    /// A provider's news for the subscribers of its capability: see `Publish`. The host sends it to a
    /// subscriber with the same shape.
    publish: Publish,
    /// Channel 0: a child exists now. Comes before any message on its channel.
    child_added: ChildInfo,
    /// Channel 0: a child's state, title or generation changed.
    child_changed: ChildInfo,
    /// Channel 0: a child is over. The last thing said about its channel.
    child_ended: ChildEnd,
    /// Channel 0: an object exists now (the service's own key; views refer to it by `ObjectInfo.views`).
    object_added: ObjectInfo,
    /// Channel 0: an object's name, dirty flag or views changed.
    object_changed: ObjectInfo,
    /// Channel 0: an object is gone.
    object_ended: ObjectEnd,
};

/// Anything that crosses the seam.
pub const Message = union(enum) {
    request: Request,
    reply: Reply,
    event: Event,
};

test "a view with no input only asks for the picture" {
    const std = @import("std");
    const v: View = .{};
    try std.testing.expect(v.input == null);
    try std.testing.expectEqual(@as(SurfaceId, 0), v.surface);
    try std.testing.expectEqual(@as(u64, 0), v.look.have);
}

test "only the same protocol version is spoken" {
    const std = @import("std");
    try std.testing.expect(speaks(version));
    try std.testing.expect(!speaks(version +% 1));
    try std.testing.expect(!speaks(0));
}

test "a tool with no surfaces lists none and has one anonymous surface" {
    const std = @import("std");
    const h: HelloReply = .{ .tool = "echo", .caps = .{ .grid = true } };
    try std.testing.expectEqual(@as(usize, 0), h.surfaces.len);
    try std.testing.expectEqual(Codec.msgpack, h.codec);
    try std.testing.expectEqual(version, h.proto);
}

test "messages are values that can be built and told apart" {
    const std = @import("std");
    const req: Message = .{
        .request = .{ .id = 7, .body = .{ .view = .{ .input = .{ .key = .{ .key = .left } } } } },
    };
    const ev: Message = .{ .event = .{ .open = .{ .path = "/tmp/a.zig" } } };
    try std.testing.expect(req == .request);
    try std.testing.expect(ev == .event);
    try std.testing.expectEqual(input.Key.left, req.request.body.view.input.?.key.key);
}

test "a service offers something if it shows itself, hosts children or provides a capability" {
    const std = @import("std");
    const none: HelloReply = .{ .tool = "x" };
    try std.testing.expect(!none.offers());
    const grid: HelloReply = .{ .tool = "x", .caps = .{ .grid = true } };
    try std.testing.expect(grid.offers());
    const host: HelloReply = .{ .tool = "x", .caps = .{ .children = true } };
    try std.testing.expect(host.offers());
    const names = [_][]const u8{"fs.watch/1"};
    const headless: HelloReply = .{ .tool = "watcher", .provides = &names };
    try std.testing.expect(headless.offers());
    try std.testing.expect(!headless.caps.grid);
}
