//! The agent pane's model, shared by both hosts: the thread (`editor.AgentPanel`) as wrapped lines for a dock `cols` wide and `rows` tall, a one-line prompt
//! with a caret at its end, and what a key does. Pure: it reads a panel and answers with an `Effect` the host carries out. The host draws `View`; it owns no
//! colours here, only `Tone`s. The thread is read-only; the person types on the prompt line (docs/design-agents.md). The tests in `agent_pane_test.zig` are the
//! specification.
const std = @import("std");
const editor = @import("editor");

/// Most bytes the prompt keeps; typing past it is dropped.
pub const max_prompt_bytes = 8 * 1024;

/// Rows the pane keeps for itself under the thread: the status row and the prompt row.
pub const footer_rows = 2;

pub const Key = enum {
    /// Sends the prompt (when there is one and no turn is on).
    enter,
    /// Takes the last character (a whole UTF-8 sequence) off the prompt.
    backspace,
    /// Clears the prompt.
    clear,
    /// Scrolls the thread up or down by the height of the thread area less one row; `end` goes back to the newest line (and follows it again).
    page_up,
    page_down,
    end,
    /// Asks the agent to stop the turn: `.cancel` while a turn is on, else `.none`.
    cancel,
};

/// What the host does after a key.
pub const Effect = union(enum) {
    none,
    /// Run `Command.agent_send` with this text (borrowed from the pane: valid until the next call).
    send: []const u8,
    /// Run `Command.agent_cancel`.
    cancel,
};

pub const Tone = enum { normal, you, agent, thought, tool, note, status, prompt, header, added, removed };

pub const Line = struct {
    tone: Tone,
    /// Already wrapped to the width, with its prefix (see `Pane.view`); made in the frame's memory.
    text: []const u8,
};

pub const View = struct {
    /// Exactly the rows to draw, top first: the thread area (blank-padded at the top with empty `normal` lines when the thread is short, so the footer is
    /// always the last two rows), then the status row, then the prompt row. `lines.len == rows` whenever `rows >= footer_rows`.
    lines: []const Line,
    /// The prompt's caret: the column (in code points from the left edge) on the last row. The prompt scrolls sideways when it is longer than the row.
    caret_col: usize,
};

pub const Pane = struct {
    prompt_buf: [max_prompt_bytes]u8 = undefined,
    prompt_len: usize = 0,
    /// How many lines the thread area is scrolled up from the newest line; 0 follows the newest.
    scroll_up: usize = 0,

    /// The pane as when the dock was closed: no prompt, following the newest line.
    pub fn reset(p: *Pane) void {
        p.prompt_len = 0;
        p.scroll_up = 0;
    }

    pub fn prompt(p: *const Pane) []const u8 {
        return p.prompt_buf[0..p.prompt_len];
    }

    /// Typed or pasted text at the end of the prompt. A line break or tab becomes a space; text that does not fit is dropped whole at a code point boundary.
    pub fn insert(p: *Pane, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) {
            const n = codePointLen(text, i);
            const b = text[i];
            if (n == 1 and (b == '\n' or b == '\r' or b == '\t')) {
                if (p.prompt_len + 1 > max_prompt_bytes) break;
                p.prompt_buf[p.prompt_len] = ' ';
                p.prompt_len += 1;
                i += 1;
                continue;
            }
            if (p.prompt_len + n > max_prompt_bytes) break;
            @memcpy(p.prompt_buf[p.prompt_len..][0..n], text[i..][0..n]);
            p.prompt_len += n;
            i += n;
        }
    }

    /// The thread in the area above the footer. A row is `prefix + text`: `you: ` for what the person sent, none for the agent, `~ ` for a thought,
    /// `* ` for a tool call, `- ` for a note. A text with line breaks is several lines; a line longer than `cols` code points is wrapped at the last space that
    /// fits (a word longer than the row is cut at `cols`), and a continuation has two spaces in place of the prefix. The status row says (dim, left to
    /// right): `no agent: set LCOD_ACP` when the panel is not configured, `working... (Esc stops it)` while a turn runs, else empty. The prompt row is `> `
    /// and the prompt.
    pub fn view(p: *const Pane, frame: std.mem.Allocator, panel: editor.AgentPanel, cols: usize, rows: usize) !View {
        const area = if (rows >= footer_rows) rows - footer_rows else 0;

        var list: std.ArrayList(Line) = .empty;
        errdefer {
            for (list.items) |l| frame.free(l.text);
            list.deinit(frame);
        }

        if (area > 0) {
            const total = threadLineCount(panel, cols);
            var start: usize = 0;
            if (total > area) {
                const max_scroll = total - area;
                const scrolled = @min(p.scroll_up, max_scroll);
                start = max_scroll - scrolled;
            }
            const shown = @min(area, total - start);
            var sink: Sink = .{
                .list = &list,
                .frame = frame,
                .start = start,
                .end = start + shown,
            };
            try walkThread(panel, cols, &sink);
        }

        if (rows >= footer_rows) {
            const pad = area - list.items.len;
            const out = try frame.alloc(Line, rows);
            errdefer frame.free(out);
            for (0..area) |i| {
                out[i] = if (i < pad) .{ .tone = .normal, .text = "" } else list.items[i - pad];
            }
            out[area] = .{ .tone = .status, .text = statusText(panel) };
            const prompt_row = try promptLine(frame, p.prompt(), cols);
            out[rows - 1] = .{ .tone = .prompt, .text = prompt_row.text };
            list.deinit(frame);
            return .{ .lines = out, .caret_col = prompt_row.caret_col };
        }

        switch (rows) {
            0 => {
                list.deinit(frame);
                return .{ .lines = &.{}, .caret_col = 0 };
            },
            else => {
                const out = try frame.alloc(Line, rows);
                errdefer frame.free(out);
                const prompt_row = try promptLine(frame, p.prompt(), cols);
                out[0] = .{ .tone = .prompt, .text = prompt_row.text };
                list.deinit(frame);
                return .{ .lines = out, .caret_col = prompt_row.caret_col };
            },
        }
    }

    /// What a key does (see `Key`). `enter` with no prompt, or while a turn is on, does nothing; with one it answers `.send` and empties the prompt (the
    /// thread follows the newest line again). The page keys move `scroll_up` within what the thread has (never above its first line).
    pub fn key(p: *Pane, k: Key, panel: editor.AgentPanel, cols: usize, rows: usize) Effect {
        const area = if (rows >= footer_rows) rows - footer_rows else 0;
        const total = if (area == 0) 0 else threadLineCount(panel, cols);
        const max_scroll = if (total > area) total - area else 0;
        if (p.scroll_up > max_scroll) p.scroll_up = max_scroll;

        switch (k) {
            .enter => {
                if (p.prompt_len == 0 or panel.running) return .none;
                const text = p.prompt_buf[0..p.prompt_len];
                p.prompt_len = 0;
                p.scroll_up = 0;
                return .{ .send = text };
            },
            .backspace => {
                var i = p.prompt_len;
                while (i > 0) {
                    i -= 1;
                    if (p.prompt_buf[i] & 0xc0 != 0x80) break;
                }
                p.prompt_len = i;
            },
            .clear => p.prompt_len = 0,
            .page_up => p.scroll_up = @min(p.scroll_up +| pageStep(area), max_scroll),
            .page_down => p.scroll_up -|= pageStep(area),
            .end => p.scroll_up = 0,
            .cancel => if (panel.running) return .cancel,
        }
        return .none;
    }
};

/// A proposal's diff as rows, for the review that takes the pane's place (`Ui` shows it): `text` is lines whose first character says what they are (`@` a header, `+` added,
/// `-` removed, anything else context). A line longer than `cols` code points goes on in the rows after it, with two spaces in front; the tone is the line's. Made in `frame`.
pub fn reviewLines(frame: std.mem.Allocator, text: []const u8, cols: usize) ![]Line {
    var list: std.ArrayList(Line) = .empty;
    errdefer list.deinit(frame);
    const width = @max(cols, 4);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const tone: Tone = if (line.len == 0) .normal else switch (line[0]) {
            '@' => .header,
            '+' => .added,
            '-' => .removed,
            else => .normal,
        };
        var at: usize = 0;
        var first = true;
        while (first or at < line.len) {
            const room = if (first) width else width - 2;
            var end = at;
            var n: usize = 0;
            while (end < line.len and n < room) : (n += 1) end += codePointLen(line, end);
            const row = if (first) try frame.dupe(u8, line[at..end]) else try std.fmt.allocPrint(frame, "  {s}", .{line[at..end]});
            try list.append(frame, .{ .tone = tone, .text = row });
            at = end;
            first = false;
        }
    }
    return list.toOwnedSlice(frame);
}

/// How many diff rows a review of `rows` pane rows shows: all but the two footer rows (at least one).
pub fn reviewArea(rows: usize) usize {
    return if (rows > footer_rows) rows - footer_rows else 1;
}

/// The review as the pane's rows: the diff from row `scroll` (clamped), then a status row `head` and a hint row. The caret is off the row (`caret_col == cols`): the review has no prompt.
pub fn reviewView(frame: std.mem.Allocator, lines: []const Line, scroll: usize, head: []const u8, cols: usize, rows: usize) !View {
    if (rows == 0) return .{ .lines = &.{}, .caret_col = 0 };
    const out = try frame.alloc(Line, rows);
    const hint: Line = .{ .tone = .status, .text = "y accepts, x rejects, Esc closes, PgUp/PgDn scroll" };
    if (rows < footer_rows) {
        out[0] = .{ .tone = .status, .text = head };
        return .{ .lines = out, .caret_col = cols };
    }
    const area = rows - footer_rows;
    const start = @min(scroll, lines.len -| @max(area, 1));
    for (0..area) |i| out[i] = if (start + i < lines.len) lines[start + i] else .{ .tone = .normal, .text = "" };
    out[area] = .{ .tone = .status, .text = head };
    out[rows - 1] = hint;
    return .{ .lines = out, .caret_col = cols };
}

/// How many lines a page key moves the thread by: the thread area less one row, but at least one.
fn pageStep(area: usize) usize {
    return @max(area -| 1, 1);
}

/// The prefix a row of that kind is drawn with, and its tone.
fn prefixFor(kind: editor.AgentRowKind) struct { text: []const u8, tone: Tone } {
    return switch (kind) {
        .you => .{ .text = "you: ", .tone = .you },
        .agent => .{ .text = "", .tone = .agent },
        .thought => .{ .text = "~ ", .tone = .thought },
        .tool => .{ .text = "* ", .tone = .tool },
        .note => .{ .text = "- ", .tone = .note },
    };
}

/// The words of the status row.
fn statusText(panel: editor.AgentPanel) []const u8 {
    if (!panel.configured) return "no agent: set LCOD_ACP, or Alt+K i a";
    if (panel.asking.len > 0) return panel.asking;
    if (panel.running) return "working... (Esc stops it)";
    return "";
}

/// Accumulates the thread lines that fall inside the visible window.
const Sink = struct {
    list: *std.ArrayList(Line),
    frame: std.mem.Allocator,
    start: usize,
    end: usize,
    index: usize = 0,

    fn push(s: *Sink, tone: Tone, prefix: []const u8, chunk: []const u8) !void {
        const at = s.index;
        s.index += 1;
        if (at < s.start or at >= s.end) return;
        const text = try s.frame.alloc(u8, prefix.len + chunk.len);
        errdefer s.frame.free(text);
        @memcpy(text[0..prefix.len], prefix);
        @memcpy(text[prefix.len..], chunk);
        try s.list.append(s.frame, .{ .tone = tone, .text = text });
    }
};

/// Walks every wrapped line of the thread in order, handing each to `sink`.
fn walkThread(panel: editor.AgentPanel, cols: usize, sink: *Sink) !void {
    for (panel.rows) |row| {
        const info = prefixFor(row.kind);
        var segments = std.mem.splitScalar(u8, row.text, '\n');
        while (segments.next()) |raw| {
            const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
            var first = true;
            var i: usize = 0;
            if (line.len == 0) {
                try sink.push(info.tone, if (first) info.text else "  ", "");
                continue;
            }
            while (i < line.len) {
                const prefix: []const u8 = if (first) info.text else "  ";
                const prefix_cp = if (first) info.text.len else 2;
                const avail = if (cols > prefix_cp) cols - prefix_cp else 1;
                const chunk = takeChunk(line, i, avail);
                try sink.push(info.tone, prefix, line[i..chunk.end]);
                i = chunk.next;
                first = false;
            }
        }
    }
}

/// How many wrapped lines the thread has for a pane `cols` wide.
fn threadLineCount(panel: editor.AgentPanel, cols: usize) usize {
    var n: usize = 0;
    for (panel.rows) |row| {
        const prefix_cp = prefixFor(row.kind).text.len;
        var segments = std.mem.splitScalar(u8, row.text, '\n');
        while (segments.next()) |raw| {
            const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
            n += wrappedCount(line, prefix_cp, cols);
        }
    }
    return n;
}

/// The number of chunks `line` wraps into, the first with a `prefix_cp` wide prefix and the rest indented by two.
fn wrappedCount(line: []const u8, prefix_cp: usize, cols: usize) usize {
    if (line.len == 0) return 1;
    var n: usize = 0;
    var first = true;
    var i: usize = 0;
    while (i < line.len) {
        const pre_cp = if (first) prefix_cp else 2;
        const avail = if (cols > pre_cp) cols - pre_cp else 1;
        const chunk = takeChunk(line, i, avail);
        n += 1;
        i = chunk.next;
        first = false;
    }
    return n;
}

/// A chunk of a line to draw: `line[start..end]`, then where the next chunk starts (`next`).
const Chunk = struct { end: usize, next: usize };

/// The next chunk of `line` from `start`: at most `avail` code points, cut at the last space that fits, and the spaces after a cut are skipped.
fn takeChunk(line: []const u8, start: usize, avail: usize) Chunk {
    const window_end = advance(line, start, avail);
    if (window_end >= line.len) return .{ .end = line.len, .next = line.len };

    var space: ?usize = null;
    var k = window_end;
    while (k > start) : (k -= 1) {
        if (line[k - 1] == ' ') {
            space = k - 1;
            break;
        }
    }
    if (space) |s| {
        if (s > start) {
            var next = s + 1;
            while (next < line.len and line[next] == ' ') next += 1;
            return .{ .end = s, .next = next };
        }
    }
    return .{ .end = window_end, .next = window_end };
}

/// The byte index after `n` code points from `start`.
fn advance(s: []const u8, start: usize, n: usize) usize {
    var i = start;
    var left = n;
    while (left > 0 and i < s.len) : (left -= 1) i += codePointLen(s, i);
    return i;
}

/// The number of code points in `s` (an invalid byte counts as one).
fn countCodePoints(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i += codePointLen(s, i);
    return n;
}

/// The byte index after `n` code points of `s`, or `s.len` past the end.
fn byteAfterCodePoints(s: []const u8, n: usize) usize {
    return advance(s, 0, n);
}

/// The length of the UTF-8 sequence at `i`; an invalid or truncated byte counts as one.
fn codePointLen(s: []const u8, i: usize) usize {
    const b = s[i];
    if (b < 0x80) return 1;
    const n = std.unicode.utf8ByteSequenceLength(b) catch return 1;
    if (i + n > s.len) return 1;
    _ = std.unicode.utf8Decode(s[i..][0..n]) catch return 1;
    return n;
}

/// The prompt row, scrolled sideways when it is wider than `cols`, and the caret's column in code points from its left edge.
const PromptLine = struct { text: []const u8, caret_col: usize };

fn promptLine(frame: std.mem.Allocator, prompt_text: []const u8, cols: usize) !PromptLine {
    if (cols == 0) return .{ .text = "", .caret_col = 0 };
    const prefix = "> ";
    const full = try frame.alloc(u8, prefix.len + prompt_text.len);
    errdefer frame.free(full);
    @memcpy(full[0..prefix.len], prefix);
    @memcpy(full[prefix.len..], prompt_text);

    const total_cp = prefix.len + countCodePoints(prompt_text);
    if (total_cp < cols) return .{ .text = full, .caret_col = total_cp };

    const visible = cols - 1;
    const skip = total_cp - visible;
    const start = byteAfterCodePoints(full, skip);
    const text = try frame.alloc(u8, full.len - start);
    @memcpy(text, full[start..]);
    frame.free(full);
    return .{ .text = text, .caret_col = visible };
}
