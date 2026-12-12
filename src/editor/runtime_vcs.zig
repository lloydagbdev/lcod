//! Version control in the runtime: the repository the root is in, the branch, for each open file the committed text and the marks of how the
//! buffer differs from it, the revert of the changed stretch under the caret, and the changed files `git status` reports (`vcs` module,
//! `docs/design-vcs.md`). Off unless the host turns it on (`LCOD_NO_VCS=1` keeps it off, like the language servers' `LCOD_NO_LSP`); with it
//! off the runtime starts no process and reads no `.git`. Part of `Runtime`; the aliases are in `runtime.zig`.
const std = @import("std");
const core = @import("root.zig");
const vcs = @import("vcs");
const eol = @import("eol.zig");
const blame = @import("blame.zig");
const Runtime = @import("runtime.zig").Runtime;

/// One open file that is compared with its committed text.
pub const Entry = struct {
    id: core.BufferId,
    /// What the last commit has of the file: its text (owned), or no comparison (untracked, unavailable).
    base: vcs.git.Base,
    /// The buffer's `changeSeq` the marks were made for, and the time (monotonic nanoseconds) it was first seen to differ from it: the marks are made
    /// again once the text has been quiet for `State.quiet_ms`.
    seq: u64,
    changed_at: ?i96 = null,
};

pub const State = struct {
    /// Off until a host turns it on. Everything below is dormant while it is off.
    enabled: bool = false,
    /// How long the text must be unchanged before the marks are made again: typing does not wait for a diff.
    quiet_ms: u32 = 150,
    /// How often the files that say what is checked out are looked at (a checkout, a commit); every `poll` when 0.
    head_poll_ms: u32 = 500,
    /// The repository the runtime's root is in (null when it is in none) and what `HEAD` said last.
    repo: ?vcs.gitdir.Repo = null,
    head: ?vcs.gitdir.Head = null,
    /// The stamp of `HEAD` and the refs (`gitdir.headStamp`) when `head` was last read: a commit on the current branch rewrites the ref
    /// file and leaves `HEAD` alone, so comparing the text of `HEAD` alone misses it.
    head_stamp: ?u64 = null,
    last_head_check: ?i96 = null,
    /// The watcher reported a change while the interval since the last head check had not passed: check when it does.
    head_dirty: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    /// The root `repo` was found from: a `set_root` changes it, and the repository is looked for again.
    checked_root: ?[]u8 = null,
    /// How often `git status` is asked for the changed files (every `poll` when 0): the list is a look at the disk, not live.
    changed_poll_ms: u32 = 3000,
    /// What `git status` said last (paths owned by the state), and when it was asked: a failing git leaves the last one.
    changed: std.ArrayList(vcs.git.ChangedFile) = .empty,
    /// Moves each time `changed` gets different contents (`Runtime.changedVersion`).
    changed_version: u64 = 0,
    last_changed_check: ?i96 = null,
    /// The watcher reported a change while the interval since the last `git status` had not passed: ask when it does.
    changed_dirty: bool = false,
    /// What the status bar shows for `head`: the branch, or `@` and the short commit (owned).
    label: std.ArrayList(u8) = .empty,
    /// Whether the caret's line is blamed (a short `git blame` process once the caret has stayed on a line). Needs `enabled` too.
    blame_enabled: bool = true,
    /// How long the caret must stay on one line (and the text unchanged) before git is asked: moving through a file starts no process.
    blame_quiet_ms: u32 = 300,
    /// What the status bar shows for the caret's line (owned; "" for none) and what it was made for: see `serviceBlame`.
    blame_text: std.ArrayList(u8) = .empty,
    blame_key: ?BlameKey = null,
    /// When `blame_key` was first seen to differ from the one `blame_text` was made for (monotonic nanoseconds): the quiet time counts from here.
    blame_changed_at: ?i96 = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        for (s.entries.items) |*e| e.base.deinit(gpa);
        s.entries.deinit(gpa);
        for (s.changed.items) |f| gpa.free(f.path);
        s.changed.deinit(gpa);
        if (s.repo) |*r| r.deinit(gpa);
        if (s.head) |*h| h.deinit(gpa);
        if (s.checked_root) |root| gpa.free(root);
        s.label.deinit(gpa);
        s.blame_text.deinit(gpa);
    }
};

/// What a blame text was made for: the same buffer, the caret on the same line, the file as it is on disk and the repository at the same commit.
/// When any of these changes the text is made again (after `blame_quiet_ms`).
pub const BlameKey = struct {
    id: core.BufferId,
    line: usize,
    /// The buffer's `changeSeq`: an edit moves lines, so the blame of a line number is another line's.
    seq: u64,
    /// `git blame` reads the file on disk, whose line numbers are the buffer's only while the buffer has no unsaved edits. So a dirty buffer is
    /// never asked: a line it changed or added says `Not committed yet` and every other line says nothing. Saving flips this, and the text is asked again.
    dirty: bool,
    /// `State.head_stamp` (a commit or a checkout): the file's history is another one.
    head_stamp: ?u64,
};

/// What the status bar shows for the caret's line of the current buffer, `blame.format`'s words ("" for none): the text `serviceBlame` last made,
/// and "" at once when it was made for another buffer or line (a stale name for the wrong line is worse than none). "" too when `enabled` or `blame_enabled` is off.
pub fn blameText(rt: *const Runtime) []const u8 {
    if (!rt.vcs.enabled or !rt.vcs.blame_enabled) return "";
    const made = rt.vcs.blame_key orelse return "";
    const key = currentBlameKey(rt) orelse return "";
    if (!sameBlameKey(made, key)) return "";
    return rt.vcs.blame_text.items;
}

/// The key of the caret now: the current buffer, its caret line, its changes, whether it is dirty, and what `HEAD` was.
fn currentBlameKey(rt: *const Runtime) ?BlameKey {
    const id = rt.ws.currentId();
    const ed = rt.ws.bufferOf(id) orelse return null;
    return .{
        .id = id,
        .line = ed.position().line,
        .seq = ed.changeSeq(),
        .dirty = ed.isDirty(),
        .head_stamp = rt.vcs.head_stamp,
    };
}

fn sameBlameKey(a: BlameKey, b: BlameKey) bool {
    return a.id == b.id and a.line == b.line and a.seq == b.seq and a.dirty == b.dirty and a.head_stamp == b.head_stamp;
}

/// Called by `poll`. Does nothing when `enabled` or `blame_enabled` is off, when there is no repository, or when the current buffer has no file
/// inside it. Otherwise: when the key (`BlameKey`) differs from the one the text was made for, notes the time; once it has stayed the same for
/// `blame_quiet_ms` (every poll when 0) asks `vcs.git.blameLine` for the caret's line and keeps `blame.format`'s text (wall clock for the age).
/// A line the buffer changed (its change mark is not `none`) or added is not asked: the text is `Not committed yet` (and a line whose answer is
/// null, an untracked file or a failing git, gives ""). At most one process per quiet period; never on a key path.
pub fn serviceBlame(rt: *Runtime) Runtime.Error!void {
    if (!rt.vcs.enabled or !rt.vcs.blame_enabled) return;
    const repo = rt.vcs.repo orelse return;
    const id = rt.ws.currentId();
    const ed = rt.ws.bufferOf(id) orelse return;
    const path = rt.ws.pathOf(id) orelse return;
    const rel = (try relativeTo(rt, path)) orelse return;
    defer rt.gpa.free(rel);

    const key: BlameKey = .{
        .id = id,
        .line = ed.position().line,
        .seq = ed.changeSeq(),
        .dirty = ed.isDirty(),
        .head_stamp = rt.vcs.head_stamp,
    };
    if (rt.vcs.blame_key) |made| {
        if (sameBlameKey(made, key)) {
            rt.vcs.blame_changed_at = null;
            return;
        }
    }
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    const since = rt.vcs.blame_changed_at orelse blk: {
        rt.vcs.blame_changed_at = now;
        break :blk now;
    };
    const quiet_ns = @as(i96, rt.vcs.blame_quiet_ms) * std.time.ns_per_ms;
    if (now - since < quiet_ns) return;

    var buf: [blame.text_max]u8 = undefined;
    var text: []const u8 = "";
    if (key.dirty) {
        // git reads the file on disk, whose line numbers are the buffer's only while nothing was edited: a changed line is not asked.
        const marks = ed.changeMarks();
        if (key.line < marks.len and marks[key.line] != .none) {
            var empty: [0]u8 = .{};
            const uncommitted: vcs.git.Blame = .{ .commit = vcs.git.Blame.not_committed, .author = &empty, .summary = &empty, .time = 0 };
            text = blame.format(&buf, uncommitted, 0);
        }
    } else if (try vcs.git.blameLine(rt.gpa, rt.io, repo, rel, key.line)) |found| {
        var b = found;
        defer b.deinit(rt.gpa);
        text = blame.format(&buf, b, realSeconds(rt));
    }
    try setBlameText(rt, text);
    rt.vcs.blame_key = key;
    rt.vcs.blame_changed_at = null;
}

/// The wall clock in seconds since the Unix epoch, for the age of a commit.
fn realSeconds(rt: *const Runtime) i64 {
    const ns = std.Io.Timestamp.now(rt.io, .real).nanoseconds;
    const seconds = @divTrunc(ns, @as(i96, std.time.ns_per_s));
    return std.math.cast(i64, seconds) orelse if (seconds < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

/// Keeps `text` for the status bar (copied) and asks a redraw when it is not what was there.
fn setBlameText(rt: *Runtime, text: []const u8) Runtime.Error!void {
    if (std.mem.eql(u8, rt.vcs.blame_text.items, text)) return;
    rt.vcs.blame_text.clearRetainingCapacity();
    try rt.vcs.blame_text.appendSlice(rt.gpa, text);
    rt.redraw = true;
}

/// What the status bar shows: the branch, `@` and the short commit when the head is detached, "" when there is no repository or `enabled` is off.
pub fn vcsBranch(rt: *const Runtime) []const u8 {
    if (!rt.vcs.enabled or rt.vcs.head == null) return "";
    return rt.vcs.label.items;
}

/// Called by `poll`. Does nothing when `enabled` is off. Otherwise: finds the repository when it has not (the root changes with `set_root`: look
/// again then), checks the stamp of `HEAD` and the ref files every `head_poll_ms` and, when it changed (a different branch or commit, or a
/// commit on the current branch), re-reads `HEAD` and loads the committed text of every entry again and makes its marks; for each open file
/// with an entry, when the buffer's text changed since the marks were made and has been quiet for `quiet_ms`, makes the marks again; and gives
/// the buffer the marks (`Buffer.setChangeMarks`). Also asks `git status` for the changed files when `changed_poll_ms` says it is due.
pub fn serviceVcs(rt: *Runtime) Runtime.Error!void {
    if (!rt.vcs.enabled) return;
    _ = try syncRepo(rt);
    const repo = rt.vcs.repo orelse return;

    // entries of buffers that are gone are dropped before anything else looks at them
    var i: usize = 0;
    while (i < rt.vcs.entries.items.len) {
        if (rt.ws.bufferOf(rt.vcs.entries.items[i].id) == null) {
            rt.vcs.entries.items[i].base.deinit(rt.gpa);
            _ = rt.vcs.entries.orderedRemove(i);
        } else {
            i += 1;
        }
    }

    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    const watched = rt.gitWatched();
    const due = if (watched) blk: {
        if (rt.watch_changed) rt.vcs.head_dirty = true;
        break :blk dirtyDue(rt.vcs.head_poll_ms, rt.vcs.last_head_check, rt.vcs.head_dirty, now);
    } else blk: {
        rt.vcs.head_dirty = false;
        break :blk timerDue(rt.vcs.head_poll_ms, rt.vcs.last_head_check, now);
    };
    if (due) {
        rt.vcs.last_head_check = now;
        rt.vcs.head_dirty = false;
        const stamp = vcs.gitdir.headStamp(rt.io, repo);
        // A checkout or a commit from outside: the ref files changed even when `HEAD` still names the same branch.
        if (rt.vcs.head_stamp == null or rt.vcs.head_stamp.? != stamp) {
            rt.vcs.head_stamp = stamp;
            _ = try readHeadNow(rt, &repo);
            try reloadAndMarkAll(rt);
        }
    }

    const quiet_ns = @as(i96, rt.vcs.quiet_ms) * std.time.ns_per_ms;
    for (rt.vcs.entries.items) |*e| {
        const ed = rt.ws.bufferOf(e.id) orelse continue;
        const seq = ed.changeSeq();
        if (seq == e.seq) {
            e.changed_at = null;
            continue;
        }
        const since = e.changed_at orelse now;
        e.changed_at = since;
        if (now - since >= quiet_ns) try markEntry(rt, e);
    }
    try serviceChanged(rt);
    try serviceBlame(rt);
}

/// Asks `git status` for the changed files when it is due (`changed_poll_ms`, every poll when 0) and keeps the answer. Off the key
/// path, like every other process here: a failure leaves the last list and is never shown.
fn serviceChanged(rt: *Runtime) Runtime.Error!void {
    const repo = rt.vcs.repo orelse {
        dropChanged(rt);
        return;
    };
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    const watched = rt.gitWatched();
    const due = if (watched) blk: {
        if (rt.watch_changed) rt.vcs.changed_dirty = true;
        break :blk dirtyDue(rt.vcs.changed_poll_ms, rt.vcs.last_changed_check, rt.vcs.changed_dirty, now);
    } else blk: {
        rt.vcs.changed_dirty = false;
        break :blk timerDue(rt.vcs.changed_poll_ms, rt.vcs.last_changed_check, now);
    };
    if (!due) return;
    rt.vcs.last_changed_check = now;
    rt.vcs.changed_dirty = false;
    const files = (try vcs.git.status(rt.gpa, rt.io, repo, rt.root)) orelse return;
    if (!sameChanged(rt.vcs.changed.items, files)) {
        rt.vcs.changed_version +%= 1;
        rt.redraw = true; // a tree shows the marks
    }
    clearChanged(rt);
    rt.vcs.changed = .fromOwnedSlice(files);
}

/// Whether two answers of `git status` say the same.
fn sameChanged(a: []const vcs.git.ChangedFile, b: []const vcs.git.ChangedFile) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.status != y.status or !std.mem.eql(u8, x.path, y.path)) return false;
    }
    return true;
}

/// Whether a check with the old timer is due: every poll when the interval is 0, the first time, then once per interval.
fn timerDue(interval_ms: u32, last: ?i96, now: i96) bool {
    if (interval_ms == 0) return true;
    const last_ns = last orelse return true;
    return now - last_ns >= @as(i96, interval_ms) * std.time.ns_per_ms;
}

/// Whether a check is due when the watcher covers the git directory: an event (the dirty flag) after at least the interval, or the safety
/// net when no event was seen at all (a watch can be missed). The first check still happens.
fn dirtyDue(interval_ms: u32, last: ?i96, dirty: bool, now: i96) bool {
    const last_ns = last orelse return true;
    if (interval_ms == 0) return true;
    const elapsed = now - last_ns;
    if (elapsed >= @as(i96, Runtime.watch_safety_ms) * std.time.ns_per_ms) return true;
    return dirty and elapsed >= @as(i96, interval_ms) * std.time.ns_per_ms;
}

/// Forgets the list because there is no repository (any more): what a tree shows changes with it.
fn dropChanged(rt: *Runtime) void {
    if (rt.vcs.changed.items.len > 0) rt.vcs.changed_version +%= 1;
    clearChanged(rt);
}

/// Forgets the changed-files list and the memory of it (`git status` will be asked again).
fn clearChanged(rt: *Runtime) void {
    for (rt.vcs.changed.items) |f| rt.gpa.free(f.path);
    rt.vcs.changed.deinit(rt.gpa);
    rt.vcs.changed = .empty;
}

/// A file was opened, saved, reloaded or renamed (`save_as`): loads its committed text (`git show HEAD:<path>`; only for a file inside the repository)
/// and makes its marks at once. A file with no committed text has no marks. Does nothing when `enabled` is off.
pub fn vcsFileChanged(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    if (!rt.vcs.enabled) return;
    if (try syncRepo(rt)) return; // the root changed: every open file, this one included, was compared again
    if (rt.vcs.repo == null) return; // outside any repository: no entry
    try refreshEntry(rt, id);
}

/// Loads the committed text of one open file and makes its marks (or drops its entry when it has no path, or is outside the repository).
fn refreshEntry(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    if (rt.ws.bufferOf(id) == null) return;
    const path = rt.ws.pathOf(id) orelse return dropEntry(rt, id);
    const rel = (try relativeTo(rt, path)) orelse return dropEntry(rt, id);
    defer rt.gpa.free(rel);
    const e = try entryFor(rt, id);
    try loadBase(rt, e, rel);
    try markEntry(rt, e);
}

/// Finds the repository again when the root changed (and the first time), and keeps `checked_root` from then on. When it changes, every entry is
/// dropped, the buffer marks are cleared, and the open files are compared again from the new repository. True when that was done (nothing else
/// needs looking at); false when the root is the one already known.
fn syncRepo(rt: *Runtime) Runtime.Error!bool {
    if (rt.vcs.checked_root) |root| {
        if (std.mem.eql(u8, root, rt.root)) return false;
    }
    for (rt.vcs.entries.items) |*e| {
        e.base.deinit(rt.gpa);
        try clearMarks(rt, e.id);
    }
    rt.vcs.entries.clearRetainingCapacity();
    dropChanged(rt);
    rt.vcs.last_changed_check = null;
    rt.vcs.changed_dirty = false;
    rt.vcs.head_dirty = false;
    if (rt.vcs.repo) |*r| r.deinit(rt.gpa);
    rt.vcs.repo = null;
    clearHead(rt);
    if (rt.vcs.checked_root) |root| rt.gpa.free(root);
    rt.vcs.checked_root = try rt.gpa.dupe(u8, rt.root);
    rt.vcs.repo = try vcs.gitdir.find(rt.gpa, rt.io, rt.root);
    const repo = rt.vcs.repo orelse return true;
    _ = try readHeadNow(rt, &repo); // a first head is not a change: there is nothing to compare yet
    rt.vcs.head_stamp = vcs.gitdir.headStamp(rt.io, repo);
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) try refreshEntry(rt, rt.ws.idAt(i));
    return true;
}

/// Reads `HEAD` and records the time. True when it differs from the last one read; the old value is freed either way.
fn readHeadNow(rt: *Runtime, repo: *const vcs.gitdir.Repo) Runtime.Error!bool {
    rt.vcs.last_head_check = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    var head = try vcs.gitdir.readHead(rt.gpa, rt.io, repo.*);
    const changed = !headEql(rt.vcs.head, head);
    if (!changed) {
        if (head) |*h| h.deinit(rt.gpa);
        return false;
    }
    if (rt.vcs.head) |*h| h.deinit(rt.gpa);
    rt.vcs.head = head;
    rt.redraw = true;
    rt.vcs.label.clearRetainingCapacity();
    if (head) |h| switch (h) {
        .branch => |b| try rt.vcs.label.appendSlice(rt.gpa, b),
        .detached => |c| {
            try rt.vcs.label.append(rt.gpa, '@');
            try rt.vcs.label.appendSlice(rt.gpa, c);
        },
    };
    return true;
}

fn clearHead(rt: *Runtime) void {
    if (rt.vcs.head) |*h| h.deinit(rt.gpa);
    rt.vcs.head = null;
    rt.vcs.head_stamp = null;
    rt.vcs.last_head_check = null;
    rt.vcs.label.clearRetainingCapacity();
}

fn headEql(a: ?vcs.gitdir.Head, b: ?vcs.gitdir.Head) bool {
    if (a == null or b == null) return a == null and b == null;
    return switch (a.?) {
        .branch => |x| switch (b.?) {
            .branch => |y| std.mem.eql(u8, x, y),
            .detached => false,
        },
        .detached => |x| switch (b.?) {
            .detached => |y| std.mem.eql(u8, x, y),
            .branch => false,
        },
    };
}

/// The path of a buffer relative to the repository root, with `/` separators, or null when it is outside the repository. The caller frees it.
fn relativeTo(rt: *Runtime, path: []const u8) Runtime.Error!?[]u8 {
    const repo = rt.vcs.repo orelse return null;
    if (path.len <= repo.root.len) return null;
    if (!std.mem.startsWith(u8, path, repo.root)) return null;
    if (!std.fs.path.isSep(path[repo.root.len])) return null;
    const rel = try rt.gpa.dupe(u8, path[repo.root.len + 1 ..]);
    for (rel) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return rel;
}

/// The entry of a buffer, if it has one.
pub fn entryOf(rt: *const Runtime, id: core.BufferId) ?*const Entry {
    for (rt.vcs.entries.items) |*e| {
        if (e.id == id) return e;
    }
    return null;
}

fn entryFor(rt: *Runtime, id: core.BufferId) Runtime.Error!*Entry {
    for (rt.vcs.entries.items) |*e| {
        if (e.id == id) return e;
    }
    try rt.vcs.entries.append(rt.gpa, .{ .id = id, .base = .unavailable, .seq = 0 });
    return &rt.vcs.entries.items[rt.vcs.entries.items.len - 1];
}

fn dropEntry(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    for (rt.vcs.entries.items, 0..) |*e, i| {
        if (e.id != id) continue;
        e.base.deinit(rt.gpa);
        _ = rt.vcs.entries.orderedRemove(i);
        break;
    }
    try clearMarks(rt, id);
}

/// Removes the change marks of a buffer that has nothing to be compared with (it is gone from the repository, or outside it).
fn clearMarks(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    const ed = rt.ws.bufferOf(id) orelse return;
    if (ed.changeMarks().len > 0) {
        try ed.setChangeMarks(&.{});
        rt.redraw = true;
    }
}

/// Loads the committed text of a file (`rel` relative to the repository root), replacing the entry's base.
fn loadBase(rt: *Runtime, e: *Entry, rel: []const u8) Runtime.Error!void {
    const repo = rt.vcs.repo orelse {
        var old = e.base;
        e.base = .unavailable;
        old.deinit(rt.gpa);
        return;
    };
    const base = try lfBase(rt, try vcs.git.headBase(rt.gpa, rt.io, repo, rel));
    e.base.deinit(rt.gpa);
    e.base = base;
}

/// The committed text with the `\r` of a crlf file taken off: the buffer's text is always lf (see `eol.zig`), so a base that
/// kept its `\r` would show every line as changed. A mixed or lf base is left as it is (and so is a mixed file's text).
fn lfBase(rt: *Runtime, base: vcs.git.Base) Runtime.Error!vcs.git.Base {
    switch (base) {
        .text => |t| {
            if (eol.detect(t) != .crlf) return base;
            const lf = eol.toLf(rt.gpa, t) catch |err| {
                rt.gpa.free(t); // the base never reached the entry: free what was read
                return err;
            };
            rt.gpa.free(t);
            return .{ .text = lf };
        },
        else => return base,
    }
}

/// Loads every entry's base again (after `HEAD` changed) and makes its marks.
fn reloadAndMarkAll(rt: *Runtime) Runtime.Error!void {
    for (rt.vcs.entries.items) |*e| {
        const path = rt.ws.pathOf(e.id) orelse continue;
        const rel = (try relativeTo(rt, path)) orelse {
            e.base.deinit(rt.gpa);
            e.base = .unavailable;
            try markEntry(rt, e);
            continue;
        };
        defer rt.gpa.free(rel);
        try loadBase(rt, e, rel);
        try markEntry(rt, e);
    }
}

/// Compares the buffer with the entry's base and gives the buffer the marks. The sequence number is stored with them: they are for the text as it
/// is now.
fn markEntry(rt: *Runtime, e: *Entry) Runtime.Error!void {
    const ed = rt.ws.bufferOf(e.id) orelse return;
    const seq = ed.changeSeq();
    const base: []const u8 = switch (e.base) {
        .text => |t| t,
        // Untracked and unavailable have no marks: showing every line added would paint build output green (design decision 7).
        .untracked, .unavailable => {
            if (ed.changeMarks().len > 0) {
                try ed.setChangeMarks(&.{});
                rt.redraw = true; // a host with nothing else to draw must repaint the gutter
            }
            e.seq = seq;
            e.changed_at = null;
            return;
        },
    };
    const text = try ed.text().toOwned(rt.gpa);
    defer rt.gpa.free(text);
    if (try vcs.diff.diffLines(rt.gpa, base, text)) |hunks| {
        defer rt.gpa.free(hunks);
        const m = try vcs.diff.marks(rt.gpa, hunks, vcs.diff.lineCount(text));
        defer rt.gpa.free(m);
        try ed.setChangeMarks(m);
        rt.redraw = true;
    } else if (ed.changeMarks().len > 0) {
        try ed.setChangeMarks(&.{});
        rt.redraw = true;
    }
    e.seq = seq;
    e.changed_at = null;
}

/// How a file differs from the last commit (staged and unstaged changes are not told apart: the editor does not stage).
pub const ChangeStatus = vcs.git.Status;

pub const ChangedFile = struct {
    /// Relative to the project's root, `/` separated (the repository's root is the project's root or an ancestor of it; an entry outside
    /// the project is left out).
    path: []const u8,
    status: ChangeStatus,
};

/// Whether `vcs_revert_hunk` would do something: version control is on, the current buffer has an entry with committed text (not
/// untracked, not unavailable), and the caret is on a line the buffer's current change marks say changed. Cheap on purpose: no diff and no
/// process at query time; the marks may be a little behind the text, and the command compares again.
pub fn revertHunkAvailable(rt: *const Runtime) bool {
    if (!rt.vcs.enabled) return false;
    const id = rt.ws.currentId();
    const ed = rt.ws.bufferOf(id) orelse return false;
    const e = entryOf(rt, id) orelse return false;
    switch (e.base) {
        .text => {},
        .untracked, .unavailable => return false,
    }
    const marks = ed.changeMarks();
    if (marks.len == 0) return false;
    const caret_line = ed.text().lineOf(ed.selections()[ed.primary].head);
    if (caret_line >= marks.len) return false;
    return marks[caret_line] != .none;
}

/// `vcs_revert_hunk`: the committed lines go back over the changed stretch (hunk) the primary caret is in, through the buffer's one
/// text-change path, so the revert is one undo step; an added stretch is removed, a modified one gets its old lines, a removed one is
/// inserted again. The hunks are made now from the buffer's current text and the entry's base (the marks may be stale). The caret goes to
/// the start of the first restored line. No stretch under the caret (or no committed text): the note "no change here", nothing else.
pub fn revertHunk(rt: *Runtime) Runtime.Error!void {
    if (!rt.vcs.enabled) return rt.setNote("no change here", .{});
    const id = rt.ws.currentId();
    const ed = rt.ws.bufferOf(id) orelse return rt.setNote("no change here", .{});
    const e = entryOf(rt, id) orelse return rt.setNote("no change here", .{});
    const base: []const u8 = switch (e.base) {
        .text => |t| t,
        .untracked, .unavailable => return rt.setNote("no change here", .{}),
    };

    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try ed.text().toOwned(a);
    const hunks = (try vcs.diff.diffLines(a, base, text)) orelse {
        return rt.setNote("the file is too large to compare", .{});
    };
    const caret_line = ed.text().lineOf(ed.selections()[ed.primary].head);
    const h = hunkAt(hunks, caret_line, vcs.diff.lineCount(text)) orelse {
        return rt.setNote("no change here", .{});
    };

    const start_byte = lineStartOf(text, h.new_start);
    const end_byte = lineStartOf(text, h.new_start + h.new_len);
    // The base lines as they are: each with its newline, except the last one when the base has no final newline.
    const raw_base = base[lineStartOf(base, h.base_start)..lineStartOf(base, h.base_start + h.base_len)];

    var replacement: std.ArrayList(u8) = .empty;
    // An insertion at the end of a line without a newline needs one before the first restored line.
    if (h.new_len == 0 and start_byte > 0 and text[start_byte - 1] != '\n') try replacement.append(a, '\n');
    // What ends the replaced region decides the last newline: the newline that follows it, or the buffer's own final newline
    // (an empty buffer has none: the base's own end is the sensible answer).
    const trailing = if (end_byte < text.len)
        true
    else if (text.len > 0)
        text[text.len - 1] == '\n'
    else
        base.len > 0 and base[base.len - 1] == '\n';
    if (raw_base.len > 0) {
        const ends_with_newline = raw_base[raw_base.len - 1] == '\n';
        if (trailing and !ends_with_newline) {
            try replacement.appendSlice(a, raw_base);
            try replacement.append(a, '\n');
        } else if (!trailing and ends_with_newline) {
            try replacement.appendSlice(a, raw_base[0 .. raw_base.len - 1]);
        } else {
            try replacement.appendSlice(a, raw_base);
        }
    }

    try ed.transact(&.{.{ .start = start_byte, .end = end_byte, .text = replacement.items }}, .keep);
    try ed.setSelections(&.{.{ .anchor = start_byte, .head = start_byte }}, 0);
    rt.redraw = true;
}

/// The hunk the caret's line is in: one with new lines covers those lines; a pure removal is at its `new_start` (the line the removal
/// mark is drawn on; at the end of the text, the last line). Hunks are apart, so there is at most one.
fn hunkAt(hunks: []const vcs.diff.Hunk, caret_line: usize, new_line_count: usize) ?vcs.diff.Hunk {
    for (hunks) |h| {
        if (h.new_len > 0) {
            if (caret_line >= h.new_start and caret_line < h.new_start + h.new_len) return h;
            continue;
        }
        const at = if (new_line_count == 0) 0 else @min(h.new_start, new_line_count - 1);
        if (caret_line == at) return h;
    }
    return null;
}

/// The offset of the first byte of line `n` (0-based) in `text`, or its end past the last line.
fn lineStartOf(text: []const u8, n: usize) usize {
    var at: usize = 0;
    var passed: usize = 0;
    while (passed < n) : (passed += 1) {
        at = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return text.len;
        at += 1;
    }
    return at;
}

/// The files that differ from the last commit, by path: `git status` is asked at most every `changed_poll_ms` from `poll` (it never blocks a key), and
/// this returns what it said last, copied into `arena`. Empty without a repository, with version control off, or before the first answer.
pub fn changedFiles(rt: *Runtime, arena: std.mem.Allocator) Runtime.Error![]const ChangedFile {
    if (!rt.vcs.enabled or rt.vcs.repo == null) return &.{};
    const out = try arena.alloc(ChangedFile, rt.vcs.changed.items.len);
    for (rt.vcs.changed.items, out) |f, *o| {
        o.* = .{ .path = try arena.dupe(u8, f.path), .status = f.status };
    }
    return out;
}
