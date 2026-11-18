//! The typed messages as MessagePack: `write` appends one message, `read` turns one back. Nothing above this
//! file knows the bytes; nothing in it knows the framing (`codec.zig` adds the length).
//!
//! **Shape.** One message is one map with string keys, so it can grow a field without breaking a reader: a
//! reader skips a key it does not know. A frame's rows are arrays, because that is the hot part: a run is a
//! string (plain), `[text, class]` or `[text, class, col]`.
//!
//!   request  {id, op, ...}      op: hello open close attach detach focus grid key text click scroll
//!                                   open_file ext
//!                                   children start_child stop_child call subscribe unsubscribe objects
//!   reply    {id, ok:true, ...} or {id, ok:false, code, error}
//!   event    {event, ...}       event: frame open focus title layout dirty ext publish child_added
//!                                   child_changed child_ended
//!                                   object_added object_changed object_ended
//!
//! The kind of an ok reply is told by the field it carries: `tool` (hello), `children` (the list), `child` (a
//! child was started), `objects` (the list), `session` (opened), `seq` (a picture), `file_lines` (a file was
//! opened), `name` (a tool's own), none (done). A field at its default is not sent.
//!
//! **Decoding** allocates only from the allocator it is given, for the arrays of a message (lines, runs,
//! classes, rows). Give it a bump allocator that is reset per message and nothing is allocated from the heap;
//! strings and the opaque `Ext.payload` borrow from the bytes read. What the bytes claim is never trusted: an
//! array longer than the bytes left to hold it is `Malformed` before anything is allocated, and nesting is
//! capped.
const std = @import("std");
const mp = @import("msgpack.zig");
const message = @import("message.zig");
const frame = @import("frame.zig");
const input = @import("input.zig");

/// Everything reading a protocol message from MessagePack can fail with.
pub const DecodeError = mp.Error || error{
    /// Valid MessagePack that is not a message of this protocol: a field missing, an op unknown, a number out
    /// of range.
    Malformed,
    /// An op or an event this version does not know. A host ignores an unknown event; a tool answers an
    /// unknown op `unsupported`.
    Unknown,
};

// ---- writing ----------------------------------------------------------------------------------------------

/// Writes one protocol message as MessagePack into `w`.
pub fn write(w: *mp.Writer, m: message.Message) !void {
    switch (m) {
        .request => |r| try writeRequest(w, r),
        .reply => |r| try writeReply(w, r),
        .event => |e| try writeEvent(w, e),
    }
}

/// A condition as a count of pairs (`@intFromBool` is one bit wide and overflows when added).
fn flag(x: bool) usize {
    return @intFromBool(x);
}

fn putStr(w: *mp.Writer, k: []const u8, v: []const u8) !void {
    try w.str(k);
    try w.str(v);
}

fn putUint(w: *mp.Writer, k: []const u8, v: u64) !void {
    try w.str(k);
    try w.uint(v);
}

fn putBool(w: *mp.Writer, k: []const u8, v: bool) !void {
    try w.str(k);
    try w.boolean(v);
}

/// `{id, op, ...}`: `n` is the number of pairs in all, those two included.
fn requestHead(w: *mp.Writer, n: usize, id: message.Id, op: []const u8) !void {
    try w.map(n);
    try putUint(w, "id", id);
    try putStr(w, "op", op);
}

fn writeRequest(w: *mp.Writer, r: message.Request) !void {
    switch (r.body) {
        .hello => |h| {
            try requestHead(w, 5 + flag(h.channels) + flag(h.capabilities), r.id, "hello");
            try putUint(w, "proto", h.proto);
            try putStr(w, "client", h.client);
            try w.str("codecs");
            try w.array(h.codecs.len);
            for (h.codecs) |c| try w.str(@tagName(c));
            if (h.channels) try putBool(w, "channels", true);
            if (h.capabilities) try putBool(w, "capabilities", true);
        },
        .open => try requestHead(w, 2, r.id, "open"),
        .close => try requestHead(w, 2, r.id, "close"),
        .attach => |a| {
            try requestHead(w, 5, r.id, "attach");
            try putUint(w, "surface", a.surface);
            try putUint(w, "rows", a.rows);
            try putUint(w, "cols", a.cols);
        },
        .detach => |s| {
            try requestHead(w, 3, r.id, "detach");
            try putUint(w, "surface", s);
        },
        .focus => |f| {
            try requestHead(w, 4, r.id, "focus");
            try putUint(w, "surface", f.surface);
            try putBool(w, "on", f.on);
        },
        .open_file => |path| {
            try requestHead(w, 3, r.id, "open_file");
            try putStr(w, "path", path);
        },
        .ext => |e| {
            try requestHead(w, 4, r.id, "ext");
            try putStr(w, "name", e.op);
            try putPayload(w, e.payload);
        },
        .view => |v| try writeView(w, r.id, v),
        .children => try requestHead(w, 2, r.id, "children"),
        .objects => try requestHead(w, 2, r.id, "objects"),
        .start_child => |s| {
            try requestHead(w, 3 + flag(s.args.len > 0), r.id, "start_child");
            try putStr(w, "source", s.source);
            if (s.args.len > 0) {
                try w.str("args");
                try w.array(s.args.len);
                for (s.args) |a| try w.str(a);
            }
        },
        .stop_child => |child| {
            try requestHead(w, 3, r.id, "stop_child");
            try putUint(w, "child", child);
        },
        .call => |c| {
            try requestHead(w, 5 + flag(c.from.len > 0), r.id, "call");
            try putStr(w, "capability", c.capability);
            try putStr(w, "name", c.op);
            try putPayload(w, c.payload);
            if (c.from.len > 0) try putStr(w, "from", c.from);
        },
        .subscribe => |s| {
            try requestHead(w, 3 + flag(s.topic.len > 0), r.id, "subscribe");
            try putStr(w, "capability", s.capability);
            if (s.topic.len > 0) try putStr(w, "topic", s.topic);
        },
        .unsubscribe => |s| {
            try requestHead(w, 3 + flag(s.topic.len > 0), r.id, "unsubscribe");
            try putStr(w, "capability", s.capability);
            if (s.topic.len > 0) try putStr(w, "topic", s.topic);
        },
    }
}

fn putPayload(w: *mp.Writer, payload: []const u8) !void {
    try w.str("payload");
    if (payload.len == 0) return w.nil();
    try w.buf.appendSlice(w.gpa, payload); // already one encoded value
}

fn modsCount(m: input.Mods) usize {
    return @as(usize, flag(m.ctrl)) + flag(m.shift) + flag(m.alt) + flag(m.super);
}

fn putMods(w: *mp.Writer, m: input.Mods) !void {
    if (m.ctrl) try putBool(w, "ctrl", true);
    if (m.shift) try putBool(w, "shift", true);
    if (m.alt) try putBool(w, "alt", true);
    if (m.super) try putBool(w, "super", true);
}

fn writeView(w: *mp.Writer, id: message.Id, v: message.View) !void {
    const op: []const u8 = if (v.input) |in| @tagName(in) else "grid";
    var n: usize = 2;
    n += flag(v.surface != 0);
    n += flag(v.look.rows != null) + flag(v.look.cols != null) + flag(v.look.ms != null);
    n += flag(v.look.have != 0);
    if (v.input) |in| n += switch (in) {
        .key => |k| 1 + @as(usize, flag(k.action != .press)) + modsCount(k.mods),
        .text => |t| 1 + @as(usize, flag(t.from_key)),
        .click => |c| 3 + @as(usize, flag(c.button != .left)) + flag(c.phase != .press) + modsCount(c.mods),
        .scroll => 1,
    };
    try requestHead(w, n, id, op);
    if (v.surface != 0) try putUint(w, "surface", v.surface);
    if (v.look.rows) |x| try putUint(w, "rows", x);
    if (v.look.cols) |x| try putUint(w, "cols", x);
    if (v.look.ms) |x| try putUint(w, "ms", x);
    if (v.look.have != 0) try putUint(w, "have", v.look.have);
    const in = v.input orelse return;
    switch (in) {
        .key => |k| {
            try putStr(w, "name", @tagName(k.key));
            if (k.action != .press) try putStr(w, "action", @tagName(k.action));
            try putMods(w, k.mods);
        },
        .text => |t| {
            try putStr(w, "text", t.utf8);
            if (t.from_key) try putBool(w, "from_key", true);
        },
        .click => |c| {
            try putUint(w, "row", c.row);
            try putUint(w, "offset", c.offset);
            try putUint(w, "col", c.col);
            if (c.button != .left) try putStr(w, "button", @tagName(c.button));
            if (c.phase != .press) try putStr(w, "phase", @tagName(c.phase));
            try putMods(w, c.mods);
        },
        .scroll => |d| {
            try w.str("delta");
            try w.int(d);
        },
    }
}

/// How many pairs `putChildInfo` writes.
fn childInfoCount(c: message.ChildInfo) usize {
    var n: usize = 2; // child, key
    n += flag(c.name.len > 0) + flag(c.kind.len > 0);
    n += flag(c.state != .starting);
    n += flag(c.generation != 0);
    n += flag(c.parent != null);
    n += flag(c.source.len > 0) + flag(c.hash.len > 0);
    return n;
}

/// `ChildInfo` as a nested map: the one writer of its shape, used by the list and by both events.
fn putChildInfo(w: *mp.Writer, c: message.ChildInfo) !void {
    try w.map(childInfoCount(c));
    try putUint(w, "child", c.child);
    try putStr(w, "key", c.key);
    if (c.name.len > 0) try putStr(w, "name", c.name);
    if (c.kind.len > 0) try putStr(w, "kind", c.kind);
    if (c.state != .starting) try putStr(w, "state", @tagName(c.state));
    if (c.generation != 0) try putUint(w, "generation", c.generation);
    if (c.parent) |p| try putUint(w, "parent", p);
    if (c.source.len > 0) try putStr(w, "source", c.source);
    if (c.hash.len > 0) try putStr(w, "hash", c.hash);
}

/// How many pairs `putObjectInfo` writes.
fn objectInfoCount(o: message.ObjectInfo) usize {
    var n: usize = 1; // key
    n += flag(o.name.len > 0) + flag(o.kind.len > 0) + flag(o.dirty);
    n += flag(o.views.len > 0);
    return n;
}

/// `ObjectInfo` as a nested map: the one writer of its shape, used by the list and by both object events.
fn putObjectInfo(w: *mp.Writer, o: message.ObjectInfo) !void {
    try w.map(objectInfoCount(o));
    try putStr(w, "key", o.key);
    if (o.name.len > 0) try putStr(w, "name", o.name);
    if (o.kind.len > 0) try putStr(w, "kind", o.kind);
    if (o.dirty) try putBool(w, "dirty", true);
    if (o.views.len > 0) {
        try w.str("views");
        try w.array(o.views.len);
        for (o.views) |v| try w.uint(v);
    }
}

fn writeReply(w: *mp.Writer, r: message.Reply) !void {
    switch (r.result) {
        .err => |e| {
            try w.map(4);
            try putUint(w, "id", r.id);
            try putBool(w, "ok", false);
            try putStr(w, "code", @tagName(e.code));
            try putStr(w, "error", e.text);
        },
        .ok => |ok| switch (ok) {
            .done => {
                try w.map(2);
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
            },
            .opened => |session| {
                try w.map(3);
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
                try putUint(w, "session", session);
            },
            .file_opened => |lines| {
                try w.map(3);
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
                try putUint(w, "file_lines", lines);
            },
            .ext => |e| {
                try w.map(4);
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
                try putStr(w, "name", e.op);
                try putPayload(w, e.payload);
            },
            .picture => |sp| {
                try w.map(2 + pictureCount(sp));
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
                try putPicture(w, sp);
            },
            .hello => |h| try writeHelloReply(w, r.id, h),
            .children => |list| {
                try w.map(3);
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
                try w.str("children");
                try w.array(list.len); // present even when empty: that is how a reader tells it from `done`
                for (list) |c| try putChildInfo(w, c);
            },
            .objects => |list| {
                try w.map(3);
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
                try w.str("objects");
                try w.array(list.len); // present even when empty: that is how a reader tells it from `done`
                for (list) |o| try putObjectInfo(w, o);
            },
            .child_started => |child| {
                try w.map(3);
                try putUint(w, "id", r.id);
                try putBool(w, "ok", true);
                try putUint(w, "child", child);
            },
        },
    }
}

fn eventHead(w: *mp.Writer, n: usize, name: []const u8) !void {
    try w.map(n);
    try putStr(w, "event", name);
}

fn writeEvent(w: *mp.Writer, e: message.Event) !void {
    switch (e) {
        .open => |o| {
            try eventHead(w, if (o.with) 3 else 2, "open");
            try putStr(w, "path", o.path);
            if (o.with) try putBool(w, "with", true);
        },
        .focus => |s| {
            try eventHead(w, 2, "focus");
            try putUint(w, "surface", s);
        },
        .layout => |i| {
            try eventHead(w, 2, "layout");
            try putUint(w, "index", i);
        },
        .dirty => |n| {
            try eventHead(w, 2, "dirty");
            try putUint(w, "count", n);
        },
        .title => |t| {
            try eventHead(w, 2 + @as(usize, flag(t.surface != 0)), "title");
            if (t.surface != 0) try putUint(w, "surface", t.surface);
            try putStr(w, "title", t.title);
        },
        .ext => |x| {
            try eventHead(w, 3, "ext");
            try putStr(w, "name", x.op);
            try putPayload(w, x.payload);
        },
        .frame => |sp| {
            try eventHead(w, 1 + pictureCount(sp), "frame");
            try putPicture(w, sp);
        },
        .child_added => |c| {
            try eventHead(w, 2, "child_added");
            try w.str("info");
            try putChildInfo(w, c);
        },
        .object_added => |o| {
            try eventHead(w, 2, "object_added");
            try w.str("info");
            try putObjectInfo(w, o);
        },
        .object_changed => |o| {
            try eventHead(w, 2, "object_changed");
            try w.str("info");
            try putObjectInfo(w, o);
        },
        .object_ended => |end| {
            try eventHead(w, 2, "object_ended");
            try putStr(w, "key", end.key);
        },
        .child_changed => |c| {
            try eventHead(w, 2, "child_changed");
            try w.str("info");
            try putChildInfo(w, c);
        },
        .publish => |p| {
            try eventHead(w, 3 + flag(p.topic.len > 0), "publish");
            try putStr(w, "capability", p.capability);
            if (p.topic.len > 0) try putStr(w, "topic", p.topic);
            try putPayload(w, p.payload);
        },
        .child_ended => |end| {
            const n = 3 + flag(end.code != 0) + flag(end.text.len > 0); // event, child, reason
            try eventHead(w, n, "child_ended");
            try putUint(w, "child", end.child);
            try putStr(w, "reason", @tagName(end.reason));
            if (end.code != 0) try putUint(w, "exit_code", end.code);
            if (end.text.len > 0) try putStr(w, "text", end.text);
        },
    }
}

// ---- pictures ----

fn cursorChangeCount(c: frame.Change(?frame.Cursor)) usize {
    return flag(c != .same);
}

/// How many pairs `putPicture` writes.
fn pictureCount(sp: message.SurfacePicture) usize {
    var n: usize = flag(sp.surface != 0);
    switch (sp.picture) {
        .whole => |p| {
            n += 2; // seq, lines
            n += flag(p.classes.len > 0) + flag(p.cursor != null) +
                flag(p.wake != null) +
                flag(p.tick != null);
        },
        .patch => |p| {
            n += 4; // seq, base, count, patch
            n += flag(p.new_classes.len > 0) + cursorChangeCount(p.cursor) +
                flag(p.wake != .same) +
                flag(p.tick != null);
        },
    }
    return n;
}

fn putPicture(w: *mp.Writer, sp: message.SurfacePicture) !void {
    if (sp.surface != 0) try putUint(w, "surface", sp.surface);
    switch (sp.picture) {
        .whole => |p| {
            try putUint(w, "seq", p.seq);
            if (p.classes.len > 0) try putClasses(w, p.classes);
            try w.str("lines");
            try w.array(p.lines.len);
            for (p.lines) |row| try putRow(w, row);
            if (p.cursor) |c| try putCursor(w, c);
            if (p.wake) |x| try putUint(w, "wake", x);
            if (p.tick) |x| try putUint(w, "tick", x);
        },
        .patch => |p| {
            try putUint(w, "seq", p.seq);
            try putUint(w, "base", p.base);
            try putUint(w, "count", p.count);
            if (p.new_classes.len > 0) try putClasses(w, p.new_classes);
            try w.str("patch");
            try w.array(p.rows.len);
            for (p.rows) |rp| {
                try w.array(if (rp.placed) 3 else 2);
                try w.uint(rp.row);
                try putRow(w, rp.runs);
                if (rp.placed) try w.boolean(true);
            }
            switch (p.cursor) {
                .same => {},
                .set => |maybe| if (maybe) |c| try putCursor(w, c) else {
                    try w.str("cursor");
                    try w.nil();
                },
            }
            switch (p.wake) {
                .same => {},
                .set => |maybe| if (maybe) |x| try putUint(w, "wake", x) else {
                    try w.str("wake");
                    try w.nil();
                },
            }
            if (p.tick) |x| try putUint(w, "tick", x);
        },
    }
}

fn putRow(w: *mp.Writer, row: frame.Row) !void {
    try w.array(row.len);
    for (row) |run| {
        if (run.class == frame.plain and run.col == null) {
            try w.str(run.text);
        } else {
            try w.array(if (run.col != null) 3 else 2);
            try w.str(run.text);
            try w.uint(run.class);
            if (run.col) |c| try w.uint(c);
        }
    }
}

fn putCursor(w: *mp.Writer, c: frame.Cursor) !void {
    try w.str("cursor");
    try w.map(if (c.shape != .bar) 3 else 2);
    try putUint(w, "row", c.row);
    try putUint(w, "offset", c.offset);
    if (c.shape != .bar) try putStr(w, "shape", @tagName(c.shape));
}

/// How many pairs `putClasses` writes for a class with a look: the name, and each field that says something.
/// A look that only has `fg`, `bg`, `bold` or `italic` writes the same bytes it did before the richer fields
/// existed, because a field at its default is not written.
fn lookCount(look: frame.ClassDef.Look) usize {
    var n: usize = 1; // name
    n += flag(look.fg != null) + flag(look.bg != null) +
        flag(look.bold) + flag(look.italic) +
        flag(look.underline != .none) + flag(look.reverse) + flag(look.dim) +
        flag(look.fg_index != null) + flag(look.bg_index != null);
    return n;
}

fn putClasses(w: *mp.Writer, classes: []const frame.ClassDef) !void {
    try w.str("classes");
    try w.array(classes.len);
    for (classes) |c| {
        const look = c.look orelse {
            try w.str(c.name);
            continue;
        };
        try w.map(lookCount(look));
        try putStr(w, "name", c.name);
        if (look.fg) |x| try putUint(w, "fg", x);
        if (look.bg) |x| try putUint(w, "bg", x);
        if (look.bold) try putBool(w, "bold", true);
        if (look.italic) try putBool(w, "italic", true);
        if (look.underline != .none) try putStr(w, "underline", @tagName(look.underline));
        if (look.reverse) try putBool(w, "reverse", true);
        if (look.dim) try putBool(w, "dim", true);
        if (look.fg_index) |x| try putUint(w, "fg_index", x);
        if (look.bg_index) |x| try putUint(w, "bg_index", x);
    }
}

// ---- hello reply ----

/// How many pairs `putSurfaceKind` writes.
fn surfaceKindCount(k: message.SurfaceKind) usize {
    var n: usize = 1; // name
    n += flag(k.label.len > 0) + flag(k.limit != .many) + flag(k.max != 0);
    return n;
}

fn writeHelloReply(w: *mp.Writer, id: message.Id, h: message.HelloReply) !void {
    var n: usize = 2 + 7; // id, ok, proto, server, tool, caps, units, accepts, codec
    n += flag(h.surfaces.len > 0) + flag(h.kinds.len > 0) +
        flag(h.layouts.len > 0) + flag(h.default_layout != null) +
        flag(h.provides.len > 0);
    try w.map(n);
    try putUint(w, "id", id);
    try putBool(w, "ok", true);
    try putUint(w, "proto", h.proto);
    try putStr(w, "server", h.server);
    try putStr(w, "tool", h.tool);
    try putStr(w, "codec", @tagName(h.codec));

    try w.str("caps");
    var caps: usize = 0;
    inline for (@typeInfo(message.Caps).@"struct".field_names) |name| caps += flag(@field(h.caps, name));
    try w.array(caps);
    inline for (@typeInfo(message.Caps).@"struct".field_names) |name|
        if (@field(h.caps, name)) try w.str(name);

    try w.str("units");
    try w.map(3);
    try putStr(w, "noun", h.units.noun);
    try putStr(w, "contents", @tagName(h.units.contents));
    try putStr(w, "instances", @tagName(h.units.instances));

    try w.str("accepts");
    try w.map(3);
    try putBool(w, "paths", h.accepts.paths);
    try putBool(w, "dirs", h.accepts.dirs);
    try w.str("extensions");
    try w.array(h.accepts.extensions.len);
    for (h.accepts.extensions) |e| try w.str(e);

    if (h.surfaces.len > 0) {
        try w.str("surfaces");
        try w.array(h.surfaces.len);
        for (h.surfaces) |s| {
            try w.map(4 + @as(usize, flag(s.placement != .tile)));
            try putStr(w, "name", s.name);
            if (s.placement != .tile) try putStr(w, "placement", @tagName(s.placement));
            try putStr(w, "title", s.title);
            try putHint(w, "min", s.min);
            try putHint(w, "max", s.max);
        }
    }
    if (h.layouts.len > 0) {
        try w.str("layouts");
        try w.array(h.layouts.len);
        for (h.layouts) |l| {
            try w.map(2);
            try putStr(w, "name", l.name);
            try w.str("nodes");
            try putNodes(w, l.nodes);
        }
    }
    if (h.kinds.len > 0) {
        try w.str("kinds");
        try w.array(h.kinds.len);
        for (h.kinds) |k| {
            try w.map(surfaceKindCount(k));
            try putStr(w, "name", k.name);
            if (k.label.len > 0) try putStr(w, "label", k.label);
            if (k.limit != .many) try putStr(w, "limit", @tagName(k.limit));
            if (k.max != 0) try putUint(w, "max", k.max);
        }
    }
    if (h.default_layout) |i| try putUint(w, "default_layout", i);
    if (h.provides.len > 0) {
        try w.str("provides");
        try w.array(h.provides.len);
        for (h.provides) |p| try w.str(p);
    }
}

fn putHint(w: *mp.Writer, k: []const u8, h: message.Hint) !void {
    try w.str(k);
    try w.array(2);
    try w.uint(h.rows);
    try w.uint(h.cols);
}

fn putNodes(w: *mp.Writer, nodes: []const message.Node) !void {
    try w.array(nodes.len);
    for (nodes) |nd| switch (nd) {
        .surface => |s| try w.uint(s),
        .group => |g| try putNodes(w, g),
    };
}

// ---- reading ----------------------------------------------------------------------------------------------

/// How deep a layout may nest (groups in groups).
const max_layout_depth = 8;

/// Every key a message may have. A key that is not here is skipped, so a newer peer's field does not break an
/// older one.
const Key = enum {
    id,
    op,
    ok,
    event,
    proto,
    client,
    codec,
    codecs,
    server,
    tool,
    caps,
    units,
    accepts,
    surfaces,
    layouts,
    default_layout,
    channels,
    capabilities,
    children,
    objects,
    kinds,
    args,
    source,
    child,
    reason,
    info,
    exit_code,
    surface,
    key,
    rows,
    cols,
    ms,
    have,
    name,
    action,
    ctrl,
    shift,
    alt,
    super,
    text,
    from_key,
    row,
    offset,
    col,
    button,
    phase,
    delta,
    path,
    with,
    session,
    file_lines,
    on,
    code,
    @"error",
    title,
    index,
    seq,
    base,
    count,
    classes,
    lines,
    patch,
    cursor,
    wake,
    tick,
    payload,
    capability,
    topic,
    from,
    provides,
};

/// The nested `info` map of an event: a child's or an object's. They are told apart by the `child` key, which
/// a child always has and an object never does, so both events can share one key on the wire.
const Info = union(enum) {
    child: message.ChildInfo,
    object: message.ObjectInfo,
};

/// What one message's map said, by key. Parsing is one pass that fills it; building the typed message is a
/// second step.
const Fields = struct {
    id: ?u32 = null,
    op: ?[]const u8 = null,
    ok: ?bool = null,
    event: ?[]const u8 = null,
    proto: ?u16 = null,
    client: ?[]const u8 = null,
    codec: ?[]const u8 = null,
    codecs: ?[]const message.Codec = null,
    server: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    caps: ?message.Caps = null,
    units: ?message.Units = null,
    accepts: ?message.Accepts = null,
    surfaces: ?[]const message.SurfaceInfo = null,
    layouts: ?[]const message.Layout = null,
    default_layout: ?u16 = null,
    channels: bool = false,
    capabilities: bool = false,
    children: ?[]const message.ChildInfo = null,
    objects: ?[]const message.ObjectInfo = null,
    kinds: ?[]const message.SurfaceKind = null,
    args: ?[]const []const u8 = null,
    source: ?[]const u8 = null,
    child: ?message.ChildId = null,
    reason: ?[]const u8 = null,
    info: ?Info = null,
    exit_code: ?u32 = null,
    surface: ?u16 = null,
    key: ?[]const u8 = null,
    rows: ?u16 = null,
    cols: ?u16 = null,
    ms: ?u64 = null,
    have: ?u64 = null,
    name: ?[]const u8 = null,
    action: ?[]const u8 = null,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,
    text: ?[]const u8 = null,
    from_key: bool = false,
    row: ?u16 = null,
    offset: ?u32 = null,
    col: ?u16 = null,
    button: ?[]const u8 = null,
    phase: ?[]const u8 = null,
    delta: ?i32 = null,
    path: ?[]const u8 = null,
    with: ?bool = null,
    session: ?u32 = null,
    file_lines: ?u32 = null,
    on: ?bool = null,
    code: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    title: ?[]const u8 = null,
    index: ?u16 = null,
    seq: ?u64 = null,
    base: ?u64 = null,
    count: ?u16 = null,
    classes: ?[]const frame.ClassDef = null,
    lines: ?[]const frame.Row = null,
    patch: ?[]const frame.RowPatch = null,
    cursor: frame.Change(?frame.Cursor) = .same,
    wake: frame.Change(?u32) = .same,
    tick: ?u64 = null,
    payload: ?[]const u8 = null,
    capability: ?[]const u8 = null,
    topic: ?[]const u8 = null,
    from: ?[]const u8 = null,
    provides: ?[]const []const u8 = null,

    fn mods(f: Fields) input.Mods {
        return .{ .ctrl = f.ctrl, .shift = f.shift, .alt = f.alt, .super = f.super };
    }
};

/// The `id` of a message, for answering one that could not be read (`Unknown`, `Malformed`): null when the
/// bytes do not get as far as an id. Reads nothing else and allocates nothing.
pub fn peekId(body: []const u8) ?message.Id {
    var cur = mp.Cursor.init(body);
    const n = cur.readMapLen() catch return null;
    if (n > cur.remaining() / 2) return null;
    for (0..n) |_| {
        const name = cur.readStr() catch return null;
        if (std.mem.eql(u8, name, "id")) return num(message.Id, &cur) catch null;
        cur.skip() catch return null;
    }
    return null;
}

/// Reads one protocol message from a MessagePack body, allocating arrays from `alloc`.
pub fn read(body: []const u8, alloc: std.mem.Allocator) DecodeError!message.Message {
    var cur = mp.Cursor.init(body);
    const f = try readFields(&cur, alloc);
    if (cur.remaining() != 0) return error.Malformed; // one message, whole
    if (f.event != null) return .{ .event = try eventFrom(f) };
    if (f.op != null) return .{ .request = try requestFrom(f) };
    if (f.ok != null) return .{ .reply = try replyFrom(f) };
    return error.Malformed;
}

fn num(comptime T: type, cur: *mp.Cursor) DecodeError!T {
    const v = try cur.readUint();
    return std.math.cast(T, v) orelse error.Malformed;
}

fn readFields(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError!Fields {
    var f: Fields = .{};
    const n = try cur.readMapLen();
    if (n > cur.remaining() / 2) return error.Malformed;
    for (0..n) |_| {
        const name = try cur.readStr();
        const k = std.meta.stringToEnum(Key, name) orelse {
            try cur.skip();
            continue;
        };
        switch (k) {
            .id => f.id = try num(u32, cur),
            .op => f.op = try cur.readStr(),
            .ok => f.ok = try cur.readBool(),
            .event => f.event = try cur.readStr(),
            .proto => f.proto = try num(u16, cur),
            .client => f.client = try cur.readStr(),
            .codec => f.codec = try cur.readStr(),
            .codecs => {
                const count = try cur.readArrayLen();
                const list = try makeSlice(message.Codec, alloc, cur, count);
                for (list) |*c| c.* = codecOf(try cur.readStr());
                f.codecs = list;
            },
            .server => f.server = try cur.readStr(),
            .tool => f.tool = try cur.readStr(),
            .caps => f.caps = try readCaps(cur),
            .units => f.units = try readUnits(cur),
            .accepts => f.accepts = try readAccepts(cur, alloc),
            .surfaces => f.surfaces = try readSurfaces(cur, alloc),
            .layouts => f.layouts = try readLayouts(cur, alloc),
            .default_layout => f.default_layout = try num(u16, cur),
            .channels => f.channels = try cur.readBool(),
            .capabilities => f.capabilities = try cur.readBool(),
            .children => f.children = try readChildren(cur, alloc),
            .objects => f.objects = try readObjects(cur, alloc),
            .kinds => f.kinds = try readKinds(cur, alloc),
            .args => f.args = try readArgs(cur, alloc),
            .source => f.source = try cur.readStr(),
            .child => f.child = try num(message.ChildId, cur),
            .reason => f.reason = try cur.readStr(),
            .info => f.info = if (try infoIsChild(cur))
                .{ .child = try readChildInfo(cur) }
            else
                .{ .object = try readObjectInfo(cur, alloc) },
            .exit_code => f.exit_code = try num(u32, cur),
            .surface => f.surface = try num(u16, cur),
            .key => f.key = try cur.readStr(),
            .rows => f.rows = try num(u16, cur),
            .cols => f.cols = try num(u16, cur),
            .ms => f.ms = try num(u64, cur),
            .have => f.have = try num(u64, cur),
            .name => f.name = try cur.readStr(),
            .action => f.action = try cur.readStr(),
            .ctrl => f.ctrl = try cur.readBool(),
            .shift => f.shift = try cur.readBool(),
            .alt => f.alt = try cur.readBool(),
            .super => f.super = try cur.readBool(),
            .text => f.text = try cur.readStr(),
            .from_key => f.from_key = try cur.readBool(),
            .row => f.row = try num(u16, cur),
            .offset => f.offset = try num(u32, cur),
            .col => f.col = try num(u16, cur),
            .button => f.button = try cur.readStr(),
            .phase => f.phase = try cur.readStr(),
            .delta => f.delta = std.math.cast(i32, try cur.readInt()) orelse return error.Malformed,
            .path => f.path = try cur.readStr(),
            .with => f.with = try cur.readBool(),
            .session => f.session = try num(u32, cur),
            .file_lines => f.file_lines = try num(u32, cur),
            .on => f.on = try cur.readBool(),
            .code => f.code = try cur.readStr(),
            .@"error" => f.@"error" = try cur.readStr(),
            .title => f.title = try cur.readStr(),
            .index => f.index = try num(u16, cur),
            .seq => f.seq = try num(u64, cur),
            .base => f.base = try num(u64, cur),
            .count => f.count = try num(u16, cur),
            .classes => f.classes = try readClasses(cur, alloc),
            .lines => f.lines = try readLines(cur, alloc),
            .patch => f.patch = try readPatch(cur, alloc),
            .cursor => f.cursor = if (try cur.peek() == .nil) blk: {
                try cur.readNil();
                break :blk .{ .set = null };
            } else .{ .set = try readCursor(cur) },
            .wake => f.wake = if (try cur.peek() == .nil) blk: {
                try cur.readNil();
                break :blk .{ .set = null };
            } else .{ .set = try num(u32, cur) },
            .tick => f.tick = try num(u64, cur),
            .payload => {
                const start = cur.pos;
                try cur.skip();
                f.payload = if (try peekAt(cur.buf, start) == .nil) &.{} else cur.buf[start..cur.pos];
            },
            .capability => f.capability = try cur.readStr(),
            .topic => f.topic = try cur.readStr(),
            .from => f.from = try cur.readStr(),
            .provides => f.provides = try readArgs(cur, alloc),
        }
    }
    return f;
}

fn peekAt(buf: []const u8, pos: usize) mp.Error!mp.Tag {
    var c = mp.Cursor{ .buf = buf, .pos = pos };
    return c.peek();
}

/// No array of a message has more elements than a `u16` numbers: rows, classes, surfaces, runs of a row. (The
/// rest of what a hostile body can ask for is bounded by the allocator the caller gives: see `scratch.zig`.)
const max_items = std.math.maxInt(u16);

/// A slice of `n` elements, only if the bytes left could hold that many (each takes at least one byte).
fn makeSlice(comptime T: type, alloc: std.mem.Allocator, cur: *const mp.Cursor, n: usize) DecodeError![]T {
    if (n > cur.remaining() or n > max_items) return error.Malformed;
    return alloc.alloc(T, n);
}

fn readCaps(cur: *mp.Cursor) DecodeError!message.Caps {
    var caps: message.Caps = .{};
    const n = try cur.readArrayLen();
    if (n > cur.remaining()) return error.Malformed;
    for (0..n) |_| {
        const name = try cur.readStr();
        inline for (@typeInfo(message.Caps).@"struct".field_names) |fname| {
            if (std.mem.eql(u8, name, fname)) @field(caps, fname) = true;
        }
    }
    return caps;
}

fn manyOf(s: []const u8) DecodeError!message.Units.Many {
    return std.meta.stringToEnum(message.Units.Many, s) orelse error.Malformed;
}

fn readUnits(cur: *mp.Cursor) DecodeError!message.Units {
    var u: message.Units = .{};
    const n = try cur.readMapLen();
    if (n > cur.remaining() / 2) return error.Malformed;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, "noun")) {
            u.noun = try cur.readStr();
        } else if (std.mem.eql(u8, k, "contents")) {
            u.contents = try manyOf(try cur.readStr());
        } else if (std.mem.eql(u8, k, "instances")) {
            u.instances = try manyOf(try cur.readStr());
        } else try cur.skip();
    }
    return u;
}

fn readAccepts(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError!message.Accepts {
    var a: message.Accepts = .{};
    const n = try cur.readMapLen();
    if (n > cur.remaining() / 2) return error.Malformed;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, "paths")) {
            a.paths = try cur.readBool();
        } else if (std.mem.eql(u8, k, "dirs")) {
            a.dirs = try cur.readBool();
        } else if (std.mem.eql(u8, k, "extensions")) {
            const m = try cur.readArrayLen();
            const list = try makeSlice([]const u8, alloc, cur, m);
            for (list) |*e| e.* = try cur.readStr();
            a.extensions = list;
        } else try cur.skip();
    }
    return a;
}

fn readHint(cur: *mp.Cursor) DecodeError!message.Hint {
    if (try cur.readArrayLen() != 2) return error.Malformed;
    return .{ .rows = try num(u16, cur), .cols = try num(u16, cur) };
}

/// One child, as the list and both events carry it. Both `child` and `key` are required; the rest has a
/// default.
fn readChildInfo(cur: *mp.Cursor) DecodeError!message.ChildInfo {
    var child: ?message.ChildId = null;
    var key: ?[]const u8 = null;
    var info: message.ChildInfo = .{ .child = 0, .key = "" };
    const n = try cur.readMapLen();
    if (n > cur.remaining() / 2) return error.Malformed;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, "child")) {
            child = try num(message.ChildId, cur);
        } else if (std.mem.eql(u8, k, "key")) {
            key = try cur.readStr();
        } else if (std.mem.eql(u8, k, "name")) {
            info.name = try cur.readStr();
        } else if (std.mem.eql(u8, k, "kind")) {
            info.kind = try cur.readStr();
        } else if (std.mem.eql(u8, k, "state")) {
            info.state = std.meta.stringToEnum(message.ChildState, try cur.readStr()) orelse
                return error.Malformed;
        } else if (std.mem.eql(u8, k, "generation")) {
            info.generation = try num(u32, cur);
        } else if (std.mem.eql(u8, k, "parent")) {
            info.parent = try num(message.ChildId, cur);
        } else if (std.mem.eql(u8, k, "source")) {
            info.source = try cur.readStr();
        } else if (std.mem.eql(u8, k, "hash")) {
            info.hash = try cur.readStr();
        } else try cur.skip();
    }
    info.child = child orelse return error.Malformed;
    info.key = key orelse return error.Malformed;
    return info;
}

fn readChildren(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const message.ChildInfo {
    const n = try cur.readArrayLen();
    const list = try makeSlice(message.ChildInfo, alloc, cur, n);
    for (list) |*c| c.* = try readChildInfo(cur);
    return list;
}

/// Whether the `info` map the cursor is on is a child's: a child always says `child`, an object never does.
/// Reads a copy of the cursor and consumes nothing, so the real reader then parses the map once.
fn infoIsChild(cur: *const mp.Cursor) DecodeError!bool {
    var c = cur.*;
    const n = try c.readMapLen();
    if (n > c.remaining() / 2) return error.Malformed;
    for (0..n) |_| {
        const k = try c.readStr();
        if (std.mem.eql(u8, k, "child")) return true;
        try c.skip();
    }
    return false;
}

/// One object, as the list and both object events carry it. `key` is required; the rest has a default, and a
/// key this version does not know is skipped.
fn readObjectInfo(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError!message.ObjectInfo {
    var key: ?[]const u8 = null;
    var info: message.ObjectInfo = .{ .key = "" };
    const n = try cur.readMapLen();
    if (n > cur.remaining() / 2) return error.Malformed;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, "key")) {
            key = try cur.readStr();
        } else if (std.mem.eql(u8, k, "name")) {
            info.name = try cur.readStr();
        } else if (std.mem.eql(u8, k, "kind")) {
            info.kind = try cur.readStr();
        } else if (std.mem.eql(u8, k, "dirty")) {
            info.dirty = try cur.readBool();
        } else if (std.mem.eql(u8, k, "views")) {
            const m = try cur.readArrayLen();
            const views = try makeSlice(message.ChildId, alloc, cur, m);
            for (views) |*v| v.* = try num(message.ChildId, cur);
            info.views = views;
        } else try cur.skip();
    }
    info.key = key orelse return error.Malformed;
    return info;
}

fn readObjects(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const message.ObjectInfo {
    const n = try cur.readArrayLen();
    const list = try makeSlice(message.ObjectInfo, alloc, cur, n);
    for (list) |*o| o.* = try readObjectInfo(cur, alloc);
    return list;
}

/// One kind of surface a service can start: `name` is required; `label`, a non-default `limit` and a nonzero
/// `max` are only written when they say something.
fn readKinds(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const message.SurfaceKind {
    const n = try cur.readArrayLen();
    const list = try makeSlice(message.SurfaceKind, alloc, cur, n);
    for (list) |*k| {
        k.* = .{ .name = "" };
        const m = try cur.readMapLen();
        if (m > cur.remaining() / 2) return error.Malformed;
        for (0..m) |_| {
            const key = try cur.readStr();
            if (std.mem.eql(u8, key, "name")) {
                k.name = try cur.readStr();
            } else if (std.mem.eql(u8, key, "label")) {
                k.label = try cur.readStr();
            } else if (std.mem.eql(u8, key, "limit")) {
                k.limit = std.meta.stringToEnum(message.KindLimit, try cur.readStr()) orelse
                    return error.Malformed;
            } else if (std.mem.eql(u8, key, "max")) {
                k.max = try num(u16, cur);
            } else try cur.skip();
        }
    }
    return list;
}

fn readArgs(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const []const u8 {
    const n = try cur.readArrayLen();
    const list = try makeSlice([]const u8, alloc, cur, n);
    for (list) |*a| a.* = try cur.readStr();
    return list;
}

fn readSurfaces(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const message.SurfaceInfo {
    const n = try cur.readArrayLen();
    const list = try makeSlice(message.SurfaceInfo, alloc, cur, n);
    for (list) |*s| {
        s.* = .{ .name = "" };
        const m = try cur.readMapLen();
        if (m > cur.remaining() / 2) return error.Malformed;
        for (0..m) |_| {
            const k = try cur.readStr();
            if (std.mem.eql(u8, k, "name")) {
                s.name = try cur.readStr();
            } else if (std.mem.eql(u8, k, "title")) {
                s.title = try cur.readStr();
            } else if (std.mem.eql(u8, k, "min")) {
                s.min = try readHint(cur);
            } else if (std.mem.eql(u8, k, "max")) {
                s.max = try readHint(cur);
            } else if (std.mem.eql(u8, k, "placement")) {
                s.placement = std.meta.stringToEnum(message.Placement, try cur.readStr()) orelse
                    .tile; // `either` (version 2) or a placement this version does not know: a tile
            } else try cur.skip();
        }
    }
    return list;
}

fn readNodes(cur: *mp.Cursor, alloc: std.mem.Allocator, depth: u32) DecodeError![]const message.Node {
    if (depth > max_layout_depth) return error.Malformed;
    const n = try cur.readArrayLen();
    const list = try makeSlice(message.Node, alloc, cur, n);
    for (list) |*nd| {
        nd.* = if (try cur.peek() == .array)
            .{ .group = try readNodes(cur, alloc, depth + 1) }
        else
            .{ .surface = try num(u16, cur) };
    }
    return list;
}

fn readLayouts(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const message.Layout {
    const n = try cur.readArrayLen();
    const list = try makeSlice(message.Layout, alloc, cur, n);
    for (list) |*l| {
        l.* = .{ .name = "", .nodes = &.{} };
        const m = try cur.readMapLen();
        if (m > cur.remaining() / 2) return error.Malformed;
        for (0..m) |_| {
            const k = try cur.readStr();
            if (std.mem.eql(u8, k, "name")) {
                l.name = try cur.readStr();
            } else if (std.mem.eql(u8, k, "nodes")) {
                l.nodes = try readNodes(cur, alloc, 0);
            } else try cur.skip();
        }
    }
    return list;
}

fn readCursor(cur: *mp.Cursor) DecodeError!frame.Cursor {
    var c: frame.Cursor = .{ .row = 0, .offset = 0 };
    const n = try cur.readMapLen();
    if (n > cur.remaining() / 2) return error.Malformed;
    for (0..n) |_| {
        const k = try cur.readStr();
        if (std.mem.eql(u8, k, "row")) {
            c.row = try num(u16, cur);
        } else if (std.mem.eql(u8, k, "offset")) {
            c.offset = try num(u32, cur);
        } else if (std.mem.eql(u8, k, "shape")) {
            c.shape = std.meta.stringToEnum(frame.Shape, try cur.readStr()) orelse return error.Malformed;
        } else try cur.skip();
    }
    return c;
}

fn readClasses(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const frame.ClassDef {
    const n = try cur.readArrayLen();
    const list = try makeSlice(frame.ClassDef, alloc, cur, n);
    for (list) |*c| {
        if (try cur.peek() == .str) {
            c.* = .{ .name = try cur.readStr() };
            continue;
        }
        c.* = .{ .name = "" };
        var look: frame.ClassDef.Look = .{};
        const m = try cur.readMapLen();
        if (m > cur.remaining() / 2) return error.Malformed;
        for (0..m) |_| {
            const k = try cur.readStr();
            if (std.mem.eql(u8, k, "name")) {
                c.name = try cur.readStr();
            } else if (std.mem.eql(u8, k, "fg")) {
                look.fg = try num(frame.Rgb, cur);
            } else if (std.mem.eql(u8, k, "bg")) {
                look.bg = try num(frame.Rgb, cur);
            } else if (std.mem.eql(u8, k, "bold")) {
                look.bold = try cur.readBool();
            } else if (std.mem.eql(u8, k, "italic")) {
                look.italic = try cur.readBool();
            } else if (std.mem.eql(u8, k, "underline")) {
                // An underline this version does not know is none: a later peer's style draws as no line.
                look.underline = std.meta.stringToEnum(frame.ClassDef.Underline, try cur.readStr()) orelse
                    .none;
            } else if (std.mem.eql(u8, k, "reverse")) {
                look.reverse = try cur.readBool();
            } else if (std.mem.eql(u8, k, "dim")) {
                look.dim = try cur.readBool();
            } else if (std.mem.eql(u8, k, "fg_index")) {
                look.fg_index = try num(u8, cur);
            } else if (std.mem.eql(u8, k, "bg_index")) {
                look.bg_index = try num(u8, cur);
            } else try cur.skip();
        }
        c.look = look;
    }
    return list;
}

fn readRow(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError!frame.Row {
    const n = try cur.readArrayLen();
    const runs = try makeSlice(frame.Run, alloc, cur, n);
    for (runs) |*r| {
        if (try cur.peek() == .str) {
            r.* = .{ .text = try cur.readStr() };
            continue;
        }
        const m = try cur.readArrayLen();
        if (m != 2 and m != 3) return error.Malformed;
        r.* = .{ .text = try cur.readStr(), .class = try num(frame.Class, cur) };
        if (m == 3) r.col = try num(u16, cur);
    }
    return runs;
}

fn readLines(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const frame.Row {
    const n = try cur.readArrayLen();
    const rows = try makeSlice(frame.Row, alloc, cur, n);
    for (rows) |*r| r.* = try readRow(cur, alloc);
    return rows;
}

fn readPatch(cur: *mp.Cursor, alloc: std.mem.Allocator) DecodeError![]const frame.RowPatch {
    const n = try cur.readArrayLen();
    const list = try makeSlice(frame.RowPatch, alloc, cur, n);
    for (list) |*rp| {
        const m = try cur.readArrayLen();
        if (m != 2 and m != 3) return error.Malformed;
        rp.* = .{ .row = try num(u16, cur), .runs = try readRow(cur, alloc) };
        if (m == 3) rp.placed = try cur.readBool();
    }
    return list;
}

// ---- from fields to messages ----

/// The codec a peer named. This version speaks one, `msgpack`, and it is the codec every peer can do: a name
/// from a peer that knows another (an older or a later version's, `wire` say) is taken as msgpack, and the
/// frames after it say whether the peer meant that.
fn codecOf(s: ?[]const u8) message.Codec {
    return std.meta.stringToEnum(message.Codec, s orelse "msgpack") orelse .msgpack;
}

const Op = enum {
    hello,
    open,
    close,
    attach,
    detach,
    focus,
    grid,
    key,
    text,
    click,
    scroll,
    open_file,
    ext,
    children,
    start_child,
    stop_child,
    call,
    subscribe,
    unsubscribe,
    objects,
};

fn requestFrom(f: Fields) DecodeError!message.Request {
    const id = f.id orelse return error.Malformed;
    const op = std.meta.stringToEnum(Op, f.op.?) orelse return error.Unknown;
    const body: message.Body = switch (op) {
        .hello => .{ .hello = .{
            .proto = f.proto orelse message.version,
            .client = f.client orelse "",
            .codecs = f.codecs orelse &.{.msgpack},
            .channels = f.channels,
            .capabilities = f.capabilities,
        } },
        .open => .open,
        .close => .close,
        .attach => .{ .attach = .{
            .surface = f.surface orelse return error.Malformed,
            .rows = f.rows orelse return error.Malformed,
            .cols = f.cols orelse return error.Malformed,
        } },
        .detach => .{ .detach = f.surface orelse return error.Malformed },
        .focus => .{ .focus = .{
            .surface = f.surface orelse return error.Malformed,
            .on = f.on orelse return error.Malformed,
        } },
        .open_file => .{ .open_file = f.path orelse return error.Malformed },
        .ext => .{ .ext = .{ .op = f.name orelse return error.Malformed, .payload = f.payload orelse &.{} } },
        .children => .children,
        .objects => .objects,
        .start_child => .{ .start_child = .{
            .source = f.source orelse return error.Malformed,
            .args = f.args orelse &.{},
        } },
        .stop_child => .{ .stop_child = f.child orelse return error.Malformed },
        .call => .{ .call = .{
            .capability = f.capability orelse return error.Malformed,
            .op = f.name orelse return error.Malformed,
            .payload = f.payload orelse &.{},
            .from = f.from orelse "",
        } },
        .subscribe => .{ .subscribe = .{
            .capability = f.capability orelse return error.Malformed,
            .topic = f.topic orelse "",
        } },
        .unsubscribe => .{ .unsubscribe = .{
            .capability = f.capability orelse return error.Malformed,
            .topic = f.topic orelse "",
        } },
        .grid, .key, .text, .click, .scroll => .{ .view = .{
            .surface = f.surface orelse 0,
            .look = .{ .rows = f.rows, .cols = f.cols, .ms = f.ms, .have = f.have orelse 0 },
            .input = switch (op) {
                .grid => null,
                .key => .{ .key = .{
                    .key = std.meta.stringToEnum(input.Key, f.name orelse return error.Malformed) orelse
                        .unknown,
                    .action = if (f.action) |a|
                        std.meta.stringToEnum(input.Action, a) orelse return error.Unknown
                    else
                        .press,
                    .mods = f.mods(),
                } },
                .text => .{ .text = .{
                    .utf8 = f.text orelse return error.Malformed,
                    .from_key = f.from_key,
                } },
                .click => .{ .click = .{
                    .row = f.row orelse return error.Malformed,
                    .offset = f.offset orelse 0,
                    .col = f.col orelse 0,
                    .button = if (f.button) |b|
                        std.meta.stringToEnum(input.Button, b) orelse return error.Unknown
                    else
                        .left,
                    .phase = if (f.phase) |p|
                        std.meta.stringToEnum(input.Phase, p) orelse return error.Unknown
                    else
                        .press,
                    .mods = f.mods(),
                } },
                .scroll => .{ .scroll = f.delta orelse return error.Malformed },
                else => unreachable,
            },
        } },
    };
    return .{ .id = id, .body = body };
}

fn pictureFrom(f: Fields) DecodeError!message.SurfacePicture {
    const seq = f.seq orelse return error.Malformed;
    const picture: frame.Picture = if (f.lines) |lines| .{ .whole = .{
        .seq = seq,
        .classes = f.classes orelse &.{},
        .lines = lines,
        .cursor = switch (f.cursor) {
            .same => null,
            .set => |c| c,
        },
        .wake = switch (f.wake) {
            .same => null,
            .set => |w| w,
        },
        .tick = f.tick,
    } } else .{ .patch = .{
        .seq = seq,
        .base = f.base orelse return error.Malformed,
        .count = f.count orelse return error.Malformed,
        .rows = f.patch orelse return error.Malformed,
        .new_classes = f.classes orelse &.{},
        .cursor = f.cursor,
        .wake = f.wake,
        .tick = f.tick,
    } };
    return .{ .surface = f.surface orelse 0, .picture = picture };
}

fn replyFrom(f: Fields) DecodeError!message.Reply {
    const id = f.id orelse return error.Malformed;
    if (!f.ok.?) {
        // a code of a newer tool is a failure to this reader: the reply, and its text, still arrive
        const code = std.meta.stringToEnum(message.ErrorCode, f.code orelse return error.Malformed) orelse
            .failed;
        return .{ .id = id, .result = .{ .err = .{ .code = code, .text = f.@"error" orelse "" } } };
    }
    const ok: message.Ok = if (f.tool != null) .{ .hello = .{
        .proto = f.proto orelse message.version,
        .server = f.server orelse "",
        .tool = f.tool.?,
        .caps = f.caps orelse .{},
        .units = f.units orelse .{},
        .accepts = f.accepts orelse .{},
        .codec = codecOf(f.codec),
        .surfaces = f.surfaces orelse &.{},
        .kinds = f.kinds orelse &.{},
        .layouts = f.layouts orelse &.{},
        .default_layout = f.default_layout,
        .provides = f.provides orelse &.{},
    } } else if (f.objects) |list|
        .{ .objects = list }
    else if (f.children) |list|
        .{ .children = list }
    else if (f.child) |child|
        .{ .child_started = child }
    else if (f.session) |s|
        .{ .opened = s }
    else if (f.seq != null)
        .{ .picture = try pictureFrom(f) }
    else if (f.file_lines) |n|
        .{ .file_opened = n }
    else if (f.name) |name|
        .{ .ext = .{ .op = name, .payload = f.payload orelse &.{} } }
    else
        .done;
    return .{ .id = id, .result = .{ .ok = ok } };
}

/// The `info` of a child event; an `info` that is an object's map (or no `info`) is a child event that was
/// damaged.
fn infoChild(f: Fields) DecodeError!message.ChildInfo {
    return switch (f.info orelse return error.Malformed) {
        .child => |c| c,
        .object => return error.Malformed,
    };
}

/// The `info` of an object event; an `info` that is a child's map (or no `info`) is an object event that was
/// damaged.
fn infoObject(f: Fields) DecodeError!message.ObjectInfo {
    return switch (f.info orelse return error.Malformed) {
        .object => |o| o,
        .child => return error.Malformed,
    };
}

fn eventFrom(f: Fields) DecodeError!message.Event {
    const Name = enum {
        frame,
        open,
        focus,
        title,
        layout,
        dirty,
        ext,
        publish,
        child_added,
        child_changed,
        child_ended,
        object_added,
        object_changed,
        object_ended,
    };
    const name = std.meta.stringToEnum(Name, f.event.?) orelse return error.Unknown;
    return switch (name) {
        .frame => .{ .frame = try pictureFrom(f) },
        .open => .{ .open = .{ .path = f.path orelse return error.Malformed, .with = f.with orelse false } },
        .focus => .{ .focus = f.surface orelse return error.Malformed },
        .title => .{ .title = .{
            .surface = f.surface orelse 0,
            .title = f.title orelse return error.Malformed,
        } },
        .layout => .{ .layout = f.index orelse return error.Malformed },
        .dirty => .{ .dirty = f.count orelse return error.Malformed },
        .ext => .{ .ext = .{ .op = f.name orelse return error.Malformed, .payload = f.payload orelse &.{} } },
        .publish => .{ .publish = .{
            .capability = f.capability orelse return error.Malformed,
            .topic = f.topic orelse "",
            .payload = f.payload orelse &.{},
        } },
        .child_added => .{ .child_added = try infoChild(f) },
        .child_changed => .{ .child_changed = try infoChild(f) },
        .child_ended => blk: {
            const child = f.child orelse return error.Malformed;
            const reason = std.meta.stringToEnum(
                message.EndReason,
                f.reason orelse return error.Malformed,
            ) orelse return error.Malformed;
            const text = f.text orelse "";
            if (text.len > message.max_child_text) return error.Malformed;
            break :blk .{ .child_ended = .{
                .child = child,
                .reason = reason,
                .code = f.exit_code orelse 0,
                .text = text,
            } };
        },
        .object_added => .{ .object_added = try infoObject(f) },
        .object_changed => .{ .object_changed = try infoObject(f) },
        .object_ended => .{ .object_ended = .{ .key = f.key orelse return error.Malformed } },
    };
}
