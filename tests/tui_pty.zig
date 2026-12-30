//! Drives the TUI through a pseudo-terminal: starts the real binary in a pty, sends keystrokes and mouse reports,
//! reads back what it drew through a small terminal emulator, and checks the screen and the exit status. POSIX only
//! (no pty on Windows). Each test starts the editor afresh, which takes a moment: libvaxis waits for the
//! terminal's answer to its capability queries before it starts, and nothing answers here.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");
const protocol = @import("protocol");

extern "c" fn forkpty(amaster: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const std.posix.winsize) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn prctl(option: c_int, ...) c_int;

const pr_set_pdeathsig = 1;

const tui_path: [*:0]const u8 = (options.tui_bin ++ "\x00")[0..options.tui_bin.len :0];
const fake_lsp_path: [*:0]const u8 = (options.fake_lsp ++ "\x00")[0..options.fake_lsp.len :0];
const fake_dap_path: [*:0]const u8 = (options.fake_dap ++ "\x00")[0..options.fake_dap.len :0];
/// `LCOD_ACP` for a test: the fake agent (as an absolute path: the editor runs in another directory) running one scenario; the header of
/// tests/fake_acp.zig lists them.
fn acpCommand(comptime scenario: []const u8) [*:0]const u8 {
    const Own = struct {
        var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    };
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const path: [*:0]const u8 = (options.fake_acp ++ "\x00")[0..options.fake_acp.len :0];
    const got = std.c.realpath(path, &real) orelse @panic("the fake agent is not built");
    const text = std.fmt.bufPrint(&Own.buf, "{s} " ++ scenario ++ "\x00", .{std.mem.span(got)}) catch unreachable;
    return @ptrCast(text.ptr);
}

// ---- keys, as a terminal sends them ----

const key = struct {
    const up = "\x1b[A";
    const down = "\x1b[B";
    const right = "\x1b[C";
    const left = "\x1b[D";
    const home = "\x1b[H";
    const end = "\x1b[F";
    const page_up = "\x1b[5~";
    const page_down = "\x1b[6~";
    const backspace = "\x7f";
    const escape = "\x1b";
    const ctrl_q = "\x11";
    const ctrl_a = "\x01";
    const ctrl_y = "\x19";
    const ctrl_z = "\x1a";
    const alt_up = "\x1b[1;3A";
    const alt_down = "\x1b[1;3B";
    const shift_right = "\x1b[1;2C";
    const shift_left = "\x1b[1;2D";
    /// A terminal with the kitty keyboard protocol sends the modifier keys themselves as events: Shift pressed (left shift is 57441), before the key it modifies.
    const shift_pressed = "\x1b[57441;2u";
    const alt_pressed = "\x1b[57443;3u";
    const f5 = "\x1b[15~";
    const f1 = "\x1bOP";
    const ctrl_p = "\x10";
    const ctrl_f = "\x06";
    const ctrl_g = "\x07";
    const ctrl_left = "\x1b[1;5D";
    const ctrl_right = "\x1b[1;5C";
    const ctrl_up = "\x1b[1;5A";
    const ctrl_down = "\x1b[1;5B";
    const ctrl_page_up = "\x1b[5;5~";
    const ctrl_page_down = "\x1b[6;5~";
    const ctrl_home = "\x1b[1;5H";
    const ctrl_end = "\x1b[1;5F";
    const alt_backspace = "\x1b\x7f";
    const ctrl_delete = "\x1b[3;5~";
    const shift_tab = "\x1b[Z";
    const delete = "\x1b[3~";
    const tab = "\t";
    const shift_down = "\x1b[1;2B";
    const alt_shift_down = "\x1b[1;4B";
    const alt_shift_up = "\x1b[1;4A";
    const ctrl_slash = "\x1f";
    const f12 = "\x1b[24~";
    const alt_left = "\x1b[1;3D";
    const alt_right = "\x1b[1;3C";
    /// The docks' direct keys: Alt+1/2/3, and Alt+Shift+1/2/3 as a US layout sends them (Alt and the shifted digit: `!`, `@`, `#`).
    const alt_1 = "\x1b1";
    const alt_2 = "\x1b2";
    const alt_3 = "\x1b3";
    const alt_shift_1 = "\x1b!";
    const alt_shift_2 = "\x1b@";
    const alt_shift_3 = "\x1b#";
    /// Add a caret above or below, and go back after a definition (they were Alt+Up, Alt+Down and Alt+Left until Alt+arrows moved the focus between panes).
    const ctrl_alt_up = "\x1b[1;7A";
    const ctrl_alt_down = "\x1b[1;7B";
    const ctrl_alt_left = "\x1b[1;7D";
    /// The pane mode (an escape then w) and the keys it takes.
    const alt_w = "\x1bw";
    const shift_f5 = "\x1b[15;2~";
    const f9 = "\x1b[20~";
    const f10 = "\x1b[21~";
    /// The leader (Alt+K, an escape then k) and its fallback (Ctrl+K).
    const leader = "\x1bk";
    const ctrl_k = "\x0b";
    /// A mouse report in SGR form: button 0 is left, 65 the wheel down; `col` and `row` are 1-based cells.
    fn click(comptime col: u16, comptime row: u16) []const u8 {
        return std.fmt.comptimePrint("\x1b[<0;{d};{d}M\x1b[<0;{d};{d}m", .{ col, row, col, row });
    }
    fn wheel_down(comptime col: u16, comptime row: u16) []const u8 {
        return std.fmt.comptimePrint("\x1b[<65;{d};{d}M", .{ col, row });
    }
};

// ---- a tiny terminal: cursor addressing, text, clears ----

const Screen = struct {
    rows: usize,
    cols: usize,
    cells: []u21,
    /// Whether the cell was written with reverse video or a background colour on (what a bar's fill is): what `filled` reports.
    fills: []bool,
    r: usize = 0,
    c: usize = 0,
    /// The pen: reverse video or a background colour is on now.
    pen_fill: bool = false,

    fn init(gpa: std.mem.Allocator, rows: usize, cols: usize) !Screen {
        const cells = try gpa.alloc(u21, rows * cols);
        errdefer gpa.free(cells);
        @memset(cells, ' ');
        const fills = try gpa.alloc(bool, rows * cols);
        @memset(fills, false);
        return .{ .rows = rows, .cols = cols, .cells = cells, .fills = fills };
    }

    fn deinit(sc: *Screen, gpa: std.mem.Allocator) void {
        gpa.free(sc.cells);
        gpa.free(sc.fills);
    }

    /// Whether the cell at (`x`, `row`) has reverse video or a background colour.
    fn filled(sc: *const Screen, x: usize, at_row: usize) bool {
        return sc.fills[at_row * sc.cols + x];
    }

    fn feed(sc: *Screen, bytes: []const u8) void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (b == 0x1b) {
                i = sc.escape(bytes, i);
            } else if (b == '\r') {
                sc.c = 0;
                i += 1;
            } else if (b < ' ' or b == 0x7f) {
                i += 1;
            } else {
                const n = std.unicode.utf8ByteSequenceLength(b) catch 1;
                const end = @min(i + n, bytes.len);
                const cp = std.unicode.utf8Decode(bytes[i..end]) catch '?';
                if (sc.r < sc.rows and sc.c < sc.cols) {
                    sc.cells[sc.r * sc.cols + sc.c] = cp;
                    sc.fills[sc.r * sc.cols + sc.c] = sc.pen_fill;
                }
                sc.c += 1;
                i = end;
            }
        }
    }

    /// Select Graphic Rendition: only what makes a fill (reverse video, a background colour) is followed.
    fn sgr(sc: *Screen, params: []const u8) void {
        if (params.len == 0) {
            sc.pen_fill = false;
            return;
        }
        var it = std.mem.tokenizeAny(u8, params, ";");
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, "0")) sc.pen_fill = false;
            if (std.mem.eql(u8, tok, "7")) sc.pen_fill = true;
            if (std.mem.eql(u8, tok, "27") or std.mem.eql(u8, tok, "49")) sc.pen_fill = false;
            if (std.mem.eql(u8, tok, "48") or std.mem.startsWith(u8, tok, "48:") or (tok.len == 2 and tok[0] == '4' and tok[1] >= '0' and tok[1] <= '7')) sc.pen_fill = true;
        }
    }

    /// Handles the escape sequence starting at `i` and returns where the text resumes.
    fn escape(sc: *Screen, bytes: []const u8, i: usize) usize {
        if (i + 1 >= bytes.len) return bytes.len;
        switch (bytes[i + 1]) {
            '[' => {
                var j = i + 2;
                while (j < bytes.len and !(bytes[j] >= 0x40 and bytes[j] <= 0x7e)) j += 1;
                if (j >= bytes.len) return bytes.len;
                const params = bytes[i + 2 .. j];
                switch (bytes[j]) {
                    'H' => {
                        var it = std.mem.splitScalar(u8, params, ';');
                        const to_row = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 1;
                        const to_col = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 1;
                        sc.r = to_row -| 1;
                        sc.c = to_col -| 1;
                    },
                    'J' => {
                        @memset(sc.cells, ' ');
                        @memset(sc.fills, false);
                    },
                    'm' => sc.sgr(params),
                    else => {},
                }
                return j + 1;
            },
            ']', '_', 'P' => { // OSC, APC, DCS: up to the string terminator
                var j = i + 2;
                while (j < bytes.len) : (j += 1) {
                    if (bytes[j] == 0x07) return j + 1;
                    if (bytes[j] == 0x1b and j + 1 < bytes.len and bytes[j + 1] == '\\') return j + 2;
                }
                return bytes.len;
            },
            else => return i + 2,
        }
    }

    /// Row `n` (0-based) as UTF-8 without trailing spaces. Caller frees.
    fn row(sc: *const Screen, gpa: std.mem.Allocator, n: usize) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (sc.cells[n * sc.cols ..][0..sc.cols]) |cp| {
            var buf: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(cp, &buf);
            try out.appendSlice(gpa, buf[0..len]);
        }
        const trimmed = std.mem.trimEnd(u8, out.items, " ");
        out.shrinkRetainingCapacity(trimmed.len);
        return out.toOwnedSlice(gpa);
    }
};

// ---- a session: the editor in a pty ----

/// The text the sample buffer used to hold, as `main` started it when no file was given. A test that works on that text
/// and names no file of its own gets a real `sample.zig` with it (the editor now starts with an empty untitled buffer).
const sample_text = "const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"héllo, tui\\n\", .{});\n}\n";

const Session = struct {
    gpa: std.mem.Allocator,
    pid: std.c.pid_t,
    master: c_int,
    rows: u16,
    cols: u16,
    out: std.ArrayList(u8) = .empty,
    exited: ?u8 = null,
    /// How many frames the editor has drawn: each is wrapped in the terminal's synchronized-output pair.
    frames: usize = 0,
    scanned: usize = 0,
    /// The temporary directory made for `sample.zig`, when the start gives no file and no `dir` either. The editor runs in
    /// it, so the buffer is named `sample.zig` (a start that names a `dir` gets the file there instead, by a relative name).
    /// Freed and removed in `deinit`.
    sample_tmp: ?std.testing.TmpDir = null,
    sample_root: ?[:0]u8 = null,

    fn start(gpa: std.mem.Allocator, rows: u16, cols: u16) !Session {
        return startIn(gpa, rows, cols, null, &.{});
    }

    /// Starts the editor in `dir` (its working directory, so its root), with these command line arguments.
    /// The editor started with no file and nothing else: what a user gets from `lcod` alone (the other starts give the tests a sample file to work on).
    fn startBare(gpa: std.mem.Allocator, rows: u16, cols: u16) !Session {
        return startFull(gpa, rows, cols, null, &.{}, "1:1", null, false, null, false, false);
    }

    fn startIn(gpa: std.mem.Allocator, rows: u16, cols: u16, dir: ?[*:0]const u8, args: []const [*:0]const u8) !Session {
        return startFull(gpa, rows, cols, dir, args, "1:1", null, false, null, true, false);
    }

    /// Like `startIn`, but with no file at all: an empty `untitled` buffer, as the editor now starts. For a test that needs
    /// its own `dir` (a save lands there) and a buffer with no file.
    fn startInUntitled(gpa: std.mem.Allocator, rows: u16, cols: u16, dir: ?[*:0]const u8) !Session {
        return startFull(gpa, rows, cols, dir, &.{}, "1:1", null, false, null, false, false);
    }

    /// Like `startIn`, with version control on (the tests that are not about it keep it off).
    fn startInVcs(gpa: std.mem.Allocator, rows: u16, cols: u16, dir: ?[*:0]const u8, args: []const [*:0]const u8) !Session {
        return startFull(gpa, rows, cols, dir, args, "1:1", null, true, null, true, false);
    }

    /// Like `startIn`, waiting for `ready` on the screen (a message takes the place of the position in the status bar).
    /// The language servers are off in every session (the editor would start a real `zls` for any .zig file), except when
    /// `lsp_server` is given: then it is the command the editor runs for Zig.
    fn startExpecting(gpa: std.mem.Allocator, rows: u16, cols: u16, dir: ?[*:0]const u8, args: []const [*:0]const u8, ready: []const u8, lsp_server: ?[*:0]const u8) !Session {
        return startFull(gpa, rows, cols, dir, args, ready, lsp_server, false, null, true, false);
    }

    /// Like `startExpecting`, with one more environment variable for the editor.
    fn startWithEnv(gpa: std.mem.Allocator, rows: u16, cols: u16, dir: ?[*:0]const u8, args: []const [*:0]const u8, ready: []const u8, lsp_server: ?[*:0]const u8, env: ?[2][*:0]const u8) !Session {
        return startFull(gpa, rows, cols, dir, args, ready, lsp_server, false, env, true, false);
    }

    /// Like `startWithEnv`, with recovery on (every other start turns it off, as `LCOD_NO_SESSION` is set) and this settings file.
    fn startRecovery(gpa: std.mem.Allocator, rows: u16, cols: u16, dir: ?[*:0]const u8, args: []const [*:0]const u8, settings: [*:0]const u8) !Session {
        return startFull(gpa, rows, cols, dir, args, "note.txt", null, false, .{ "LCOD_CONFIG", settings }, true, true);
    }

    /// Every other start goes through this one: `vcs` turns version control on (off by default: the tests that are not about it must not run git), `env`
    /// is one more environment variable for the editor. `sample` gives a start with no file the old sample text in a real file
    /// (see `sample_tmp`); `false` is the editor's own start, an empty untitled buffer. `recovery` leaves `LCOD_NO_RECOVERY` unset.
    fn startFull(gpa: std.mem.Allocator, rows: u16, cols: u16, dir: ?[*:0]const u8, args: []const [*:0]const u8, ready: []const u8, lsp_server: ?[*:0]const u8, vcs: bool, env: ?[2][*:0]const u8, sample: bool, recovery: bool) !Session {
        var sample_tmp: ?std.testing.TmpDir = null;
        errdefer if (sample_tmp) |*t| t.cleanup();
        var sample_root: ?[:0]u8 = null;
        errdefer if (sample_root) |r| gpa.free(r);
        var effective_dir = dir;
        var sample_arg: ?[*:0]const u8 = null;
        if (sample and args.len == 0) {
            if (dir) |d| {
                // in the test's own root, with a relative name: the status line stays short, and the two tests that give a
                // `dir` here and no file do not mind the extra `sample.zig` (they check other files, and search for other text)
                var the_dir = try std.Io.Dir.cwd().openDir(std.testing.io, std.mem.span(d), .{});
                defer the_dir.close(std.testing.io);
                try the_dir.writeFile(std.testing.io, .{ .sub_path = "sample.zig", .data = sample_text });
                sample_arg = "sample.zig";
            } else {
                // a directory of its own, which the child runs in, so the buffer's name is `sample.zig`
                sample_tmp = std.testing.tmpDir(.{});
                sample_root = try sample_tmp.?.dir.realPathFileAlloc(std.testing.io, ".", gpa);
                try sample_tmp.?.dir.writeFile(std.testing.io, .{ .sub_path = "sample.zig", .data = sample_text });
                effective_dir = sample_root.?.ptr;
                sample_arg = "sample.zig";
            }
        }
        var master: c_int = -1;
        // the editor's path may be relative to here, and the child changes directory before it runs it
        const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
        defer gpa.free(cwd);
        const exe = try std.fs.path.resolveAlloc(gpa, &.{ cwd, std.mem.span(tui_path) });
        defer gpa.free(exe);
        const exe_z = try gpa.dupeSentinel(u8, exe, 0);
        defer gpa.free(exe_z);
        // The editor's window bar shows the root folder, with HOME written as `~`. A test session's root is a temporary directory
        // with a long path, which would push the diagnostic or the debugger's words off the 80 cells: make the session's own directory
        // its home, so the bar says `~` (this is where the child runs, so the root is exactly it).
        const home = if (effective_dir) |d| std.mem.span(d) else cwd;
        const home_z = try gpa.dupeSentinel(u8, home, 0);
        defer gpa.free(home_z);
        const size: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        const pid = forkpty(&master, null, null, &size);
        if (pid < 0) return error.ForkptyFailed;
        if (pid == 0) {
            // if this test process dies (a crash, a timeout kill), the editor must not outlive it
            if (builtin.os.tag == .linux) _ = prctl(pr_set_pdeathsig, @as(c_ulong, 9));
            _ = setenv("TERM", "xterm-256color", 1);
            _ = unsetenv("NO_COLOR"); // the build runner may set it, and the editor would then (rightly) send no colours
            // The user's own settings file and syntax choice must not leak into a test: no settings file unless the test names one.
            _ = setenv("LCOD_CONFIG", "/nonexistent/lcod-pty-tests/settings.zon", 1);
            _ = unsetenv("LCOD_SYNTAX");
            _ = setenv("LCOD_NO_LSP", "1", 1);
            // A child that runs in the repository's own directory must not keep a session there (the next bare start would restore it)
            if (effective_dir == null) _ = setenv("LCOD_NO_SESSION", "1", 1) else _ = unsetenv("LCOD_NO_SESSION");
            // Recovery too: a test must not read or write the user's copies. One test turns it back on (`startRecovery`).
            if (recovery) _ = unsetenv("LCOD_NO_RECOVERY") else _ = setenv("LCOD_NO_RECOVERY", "1", 1);
            if (vcs) _ = unsetenv("LCOD_NO_VCS") else _ = setenv("LCOD_NO_VCS", "1", 1);
            if (lsp_server) |path| {
                _ = unsetenv("LCOD_NO_LSP");
                _ = setenv("LCOD_LSP_ZIG", path, 1);
            }
            if (env) |pair| _ = setenv(pair[0], pair[1], 1);
            if (effective_dir) |d| if (chdir(d) != 0) std.c._exit(126);
            _ = setenv("HOME", home_z.ptr, 1);
            var argv = [_:null]?[*:0]const u8{ exe_z, null, null, null, null };
            var arg_count: usize = 1;
            if (sample_arg) |a| {
                argv[arg_count] = a;
                arg_count += 1;
            }
            for (args, arg_count..) |a, i| argv[i] = a;
            _ = std.c.execve(exe_z, &argv, std.c.environ);
            std.c._exit(127);
        }
        var s: Session = .{
            .gpa = gpa,
            .pid = pid,
            .master = master,
            .rows = rows,
            .cols = cols,
            .sample_tmp = sample_tmp,
            .sample_root = sample_root,
        };
        sample_tmp = null;
        sample_root = null;
        errdefer s.deinit();
        try s.waitForText(ready);
        return s;
    }

    fn deinit(s: *Session) void {
        if (s.exited == null) {
            _ = std.c.kill(s.pid, .KILL);
            var status: c_int = 0;
            _ = std.c.waitpid(s.pid, &status, 0);
        }
        _ = close(s.master);
        s.out.deinit(s.gpa);
        // the child is gone: its directory (the sample file, and the working directory of a bare-dir start) can go
        if (s.sample_root) |r| s.gpa.free(r);
        if (s.sample_tmp) |*t| t.cleanup();
    }

    fn nowMs() i64 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }

    /// Reads whatever the editor has written, for up to `ms`. False when the editor has closed its end.
    fn pump(s: *Session, ms: i64) !bool {
        const deadline = nowMs() + ms;
        while (true) {
            const left = deadline - nowMs();
            if (left <= 0) return true;
            var fds = [_]std.c.pollfd{.{ .fd = s.master, .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&fds, 1, @intCast(@min(left, 50)));
            if (ready <= 0) continue;
            var buf: [4096]u8 = undefined;
            const n = std.c.read(s.master, &buf, buf.len);
            if (n <= 0) return false;
            try s.out.appendSlice(s.gpa, buf[0..@intCast(n)]);
            s.countFrames();
        }
    }

    /// Counts the new synchronized-output openings in what the editor has written: one per frame it drew.
    fn countFrames(s: *Session) void {
        const needle = "\x1b[?2026h";
        var i = s.scanned;
        while (i + needle.len <= s.out.items.len) : (i += 1) {
            if (std.mem.startsWith(u8, s.out.items[i..], needle)) {
                s.frames += 1;
                i += needle.len - 1;
            }
        }
        s.scanned = if (s.out.items.len >= needle.len - 1) s.out.items.len - (needle.len - 1) else 0;
    }

    fn write(s: *Session, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = std.c.write(s.master, rest.ptr, rest.len);
            if (n <= 0) return error.WriteFailed;
            rest = rest[@intCast(n)..];
        }
    }

    /// Sends `bytes` and lets the editor react.
    fn send(s: *Session, bytes: []const u8) !void {
        try s.write(bytes);
        _ = try s.pump(150);
    }

    /// The screen as it is now. Caller calls `deinit`.
    fn screen(s: *Session) !Screen {
        var sc = try Screen.init(s.gpa, s.rows, s.cols);
        sc.feed(s.out.items);
        return sc;
    }

    fn rowText(s: *Session, n: usize) ![]u8 {
        var sc = try s.screen();
        defer sc.deinit(s.gpa);
        return sc.row(s.gpa, n);
    }

    /// Whether row `n` (0-based) of the screen contains `needle`.
    fn rowHas(s: *Session, n: usize, needle: []const u8) !bool {
        const text = try s.rowText(n);
        defer s.gpa.free(text);
        return std.mem.indexOf(u8, text, needle) != null;
    }

    fn screenHas(s: *Session, needle: []const u8) !bool {
        var sc = try s.screen();
        defer sc.deinit(s.gpa);
        for (0..sc.rows) |n| {
            const text = try sc.row(s.gpa, n);
            defer s.gpa.free(text);
            if (std.mem.indexOf(u8, text, needle) != null) return true;
        }
        return false;
    }

    /// Waits until `needle` is on the screen; the failure shows the screen.
    fn waitForText(s: *Session, needle: []const u8) !void {
        const deadline = nowMs() + 8000;
        while (nowMs() < deadline) {
            if (try s.screenHas(needle)) return;
            if (!try s.pump(50)) break;
        }
        s.dump();
        std.debug.print("waiting for: {s}\n", .{needle});
        return error.TextNeverAppeared;
    }

    /// Waits until `needle` is no longer on the screen; the failure shows the screen.
    fn waitForTextGone(s: *Session, needle: []const u8) !void {
        const deadline = nowMs() + 8000;
        while (nowMs() < deadline) {
            if (!try s.screenHas(needle)) return;
            if (!try s.pump(50)) break;
        }
        s.dump();
        std.debug.print("waiting for it to go: {s}\n", .{needle});
        return error.TextNeverWent;
    }

    fn dump(s: *Session) void {
        var sc = s.screen() catch return;
        defer sc.deinit(s.gpa);
        std.debug.print("---- screen ----\n", .{});
        for (0..sc.rows) |n| {
            const text = sc.row(s.gpa, n) catch return;
            defer s.gpa.free(text);
            std.debug.print("{d:>2}|{s}\n", .{ n + 1, text });
        }
    }

    /// Waits for the editor to exit and returns its exit status.
    fn waitExit(s: *Session) !u8 {
        const deadline = nowMs() + 8000;
        while (nowMs() < deadline) {
            var status: c_int = 0;
            const done = std.c.waitpid(s.pid, &status, std.c.W.NOHANG);
            if (done == s.pid) {
                s.exited = std.c.W.EXITSTATUS(@bitCast(status));
                return s.exited.?;
            }
            _ = try s.pump(50);
        }
        return error.DidNotExit;
    }

    fn resize(s: *Session, rows: u16, cols: u16) !void {
        const size: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        if (ioctl(s.master, std.posix.T.IOCSWINSZ, &size) != 0) return error.ResizeFailed;
        // the emulator keeps its original size: the editor clears it and redraws at the new one
    }
};

fn expectRow(s: *Session, n: usize, contains: []const u8) !void {
    const text = try s.rowText(n);
    defer s.gpa.free(text);
    if (std.mem.indexOf(u8, text, contains) == null) {
        s.dump();
        std.debug.print("row {d} should contain: {s}\n", .{ n + 1, contains });
        return error.RowMismatch;
    }
}

/// Waits until row `n` contains `needle`.
fn waitForRow(s: *Session, n: usize, needle: []const u8) !void {
    const deadline = Session.nowMs() + 8000;
    while (Session.nowMs() < deadline) {
        const text = try s.rowText(n);
        defer s.gpa.free(text);
        if (std.mem.indexOf(u8, text, needle) != null) return;
        if (!try s.pump(50)) break;
    }
    s.dump();
    std.debug.print("row {d} should contain: {s}\n", .{ n + 1, needle });
    return error.RowNeverAppeared;
}

/// A file's text: `L1` through `L<count>`, one per line. Caller frees.
fn numberedLines(gpa: std.mem.Allocator, count: usize) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var buf: [32]u8 = undefined;
    for (1..count + 1) |n| {
        const line = try std.fmt.bufPrint(&buf, "L{d}\n", .{n});
        try text.appendSlice(gpa, line);
    }
    return text.toOwnedSlice(gpa);
}

// ---- the tests ----

/// The rows of a 24-row terminal: the panes' own bars (one under each pane: for the panes at the bottom this row) and the window's global bar, the last row.
const status_row = 22;
const global_row = 23;

test "it draws the text and the status, and Ctrl+Q ends it cleanly" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try expectRow(&s, 0, "1 const std = @import(\"std\");");
    try expectRow(&s, 2, "3 pub fn main() void {");
    try expectRow(&s, 3, "héllo, tui");
    try expectRow(&s, status_row, "1:1  6 lines");

    try s.send(key.ctrl_q);
    try std.testing.expectEqual(@as(u8, 0), try s.waitExit());
}

test "with no file the editor starts with an empty untitled buffer, not a sample program" {
    var s = try Session.startBare(std.testing.allocator, 24, 80);
    defer s.deinit();
    try expectRow(&s, status_row, "untitled");
    try expectRow(&s, status_row, "1:1  1 lines");
    const row = try s.rowText(0);
    defer s.gpa.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "const") == null);
    try s.send("hi");
    try s.waitForText("1:3");
    try expectRow(&s, 0, "1 hi");
}

test "typed text goes in, non-ASCII counts as one column, and backspace takes it back" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send("hé");
    try s.waitForText("1:3");
    try expectRow(&s, 0, "héconst std");
    try s.send(key.backspace);
    try s.waitForText("1:2");
    try expectRow(&s, 0, "hconst std");
}

test "a line longer than the window scrolls sideways: the view follows the caret, and Home brings the start back" {
    var s = try Session.start(std.testing.allocator, 24, 40); // the text is 35 cells wide
    defer s.deinit();
    var typed: [100]u8 = undefined;
    for (0..10) |block| {
        typed[block * 10] = 'A' + @as(u8, @intCast(block));
        @memcpy(typed[block * 10 + 1 ..][0..9], "123456789");
    }
    try s.send(&typed);
    try waitForRow(&s, status_row, "1:101"); // the pane's bar says where the caret is
    // the caret is at cell 100: the view starts at 100 + 4 (margin) + 1 - 35 = 70, block H; the rest of the line follows
    try waitForRow(&s, 0, "H123456789I123456789J123456789const");
    const row = try s.rowText(0);
    defer s.gpa.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "A123456789") == null);

    try s.send(key.home);
    try waitForRow(&s, status_row, "1:1  6 lines");
    try waitForRow(&s, 0, "A123456789B123456789C123456789D12");
    try s.send(key.end);
    try waitForRow(&s, status_row, "1:128"); // the typed 100 and the 27 of the first line, plus one
    try s.send("Z");
    try waitForRow(&s, status_row, "1:129");
    try waitForRow(&s, 0, "Z"); // the caret's own cell is in view
}

test "arrows move, and Home and End go to the ends of the line" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.down ++ key.down ++ key.right ++ key.right);
    try s.waitForText("3:3");
    try s.send(key.end);
    try s.waitForText("3:21"); // "pub fn main() void {" is 20 characters: the cursor goes after the last
    try s.send(key.home);
    try s.waitForText("3:1");
}

test "going past the first line ends at the very start, and past the last line at the very end" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();

    // on the first line, Up goes to its very first position
    try s.send(key.right ++ key.right ++ key.right);
    try s.waitForText("1:4");
    try s.send(key.up);
    try s.waitForText("1:1");

    // Down keeps going to the last line (the empty one after the final newline) and stays there
    for (0..12) |_| try s.write(key.down);
    _ = try s.pump(150);
    try s.waitForText("6:1");

    // with text on the last line, Down on it goes to the very end of the text
    try s.send(key.backspace); // joins the last line to "}"
    try s.waitForText("5:2");
    try s.send(key.home);
    try s.waitForText("5:1");
    try s.send(key.down);
    try s.waitForText("5:2");
    try s.send(key.page_up);
    try s.send(key.page_up);
    try s.waitForText("1:1");
}

test "the wheel scrolls without moving the cursor, and typing brings the cursor back into view" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.wheel_down(10, 5));
    try s.waitForText("   4     std.debug.print"); // line 4 is the first row
    try expectRow(&s, 0, "4     std.debug.print");
    try expectRow(&s, status_row, "1:1"); // the cursor did not move

    // the next frame does not snap the view back: a wheel turn is not undone by anything but a command
    try s.send(key.wheel_down(10, 5));
    try expectRow(&s, 0, "   6"); // line 6, the last, is now the first row: the wheel stops at the end of the text

    try s.send("x"); // a command moves the cursor: it is revealed again
    try s.waitForText("1:2");
    try expectRow(&s, 0, "1 xconst std");
}

test "the wheel over a list moves its selection and leaves the text; the file browser shows sizes" {
    var d = try Dir.init(&.{ .{ "a.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n" }, .{ "b.txt", "beta\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.send(key.leader ++ "fb");
    try s.waitForText("     5 B  "); // b.txt's size, then its time
    try s.send(key.wheel_down(10, 20));
    try s.send(key.wheel_down(10, 20));
    try s.send("\r"); // `..`, a.txt, then b.txt is two turns down
    try s.waitForText("beta");
}

test "300 wheel turns in one write scroll 900 lines and draw far fewer frames than events" {
    var d = try Dir.init(&.{});
    defer d.deinit();
    const text = try numberedLines(std.testing.allocator, 5000);
    defer std.testing.allocator.free(text);
    try d.write("lines.txt", text);
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"lines.txt"});
    defer s.deinit();

    var burst: std.ArrayList(u8) = .empty;
    defer burst.deinit(std.testing.allocator);
    for (0..300) |_| try burst.appendSlice(std.testing.allocator, key.wheel_down(10, 5));
    try s.write(burst.items);
    _ = try s.pump(1000);

    // 300 turns of 3 lines: the 901st line is the first row
    try waitForRow(&s, 0, "901 L901");
    try std.testing.expect(s.frames <= 60);
}

test "wheel turns sent one at a time each scroll three lines" {
    var d = try Dir.init(&.{});
    defer d.deinit();
    const text = try numberedLines(std.testing.allocator, 5000);
    defer std.testing.allocator.free(text);
    try d.write("lines.txt", text);
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"lines.txt"});
    defer s.deinit();

    try s.send(key.wheel_down(10, 5));
    try waitForRow(&s, 0, "4 L4");
    try s.send(key.wheel_down(10, 5));
    try waitForRow(&s, 0, "7 L7");
    try s.send(key.wheel_down(10, 5));
    try waitForRow(&s, 0, "10 L10");
}

test "LCOD_TUI_TRACE appends numeric fields, one line per loop iteration" {
    var d = try Dir.init(&.{.{ "a.txt", "one\ntwo\nthree\n" }});
    defer d.deinit();
    const trace_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/trace.txt", .{d.path}, 0);
    defer std.testing.allocator.free(trace_path);
    var s = try Session.startWithEnv(
        std.testing.allocator,
        24,
        80,
        d.path,
        &.{"a.txt"},
        "1:1",
        null,
        .{ "LCOD_TUI_TRACE", trace_path },
    );
    defer s.deinit();
    try s.send(key.wheel_down(10, 5));
    _ = try s.pump(200);

    const data = try d.read("trace.txt");
    defer std.testing.allocator.free(data);
    var lines: usize = 0;
    var by_line = std.mem.splitScalar(u8, data, '\n');
    while (by_line.next()) |line| {
        if (line.len == 0) continue;
        lines += 1;
        var fields: usize = 0;
        var by_field = std.mem.splitScalar(u8, line, ' ');
        while (by_field.next()) |field| {
            _ = std.fmt.parseInt(i64, field, 10) catch {
                std.debug.print("trace line: {s}\n", .{line});
                return error.TraceFieldNotANumber;
            };
            fields += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), fields);
    }
    try std.testing.expect(lines > 0);
}

test "a page moves by a screenful: the screen is taller than the text, so Page Down goes to the end" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.page_down);
    try s.waitForText("6:1"); // the last line (empty) is within a page
    try s.send(key.page_down);
    try s.waitForText("6:1"); // and past it nothing moves further
    try s.send(key.page_up);
    try s.waitForText("1:1");
}

test "a caret on each of three lines: typing goes to all, and undo takes it back in one step" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_alt_down ++ key.ctrl_alt_down);
    try s.waitForText("3 carets");
    try s.send("x");
    try s.waitForText("3:2");
    try expectRow(&s, 0, "1 xconst std");
    try expectRow(&s, 1, "2 x");
    try expectRow(&s, 2, "3 xpub fn main");

    try s.send(key.ctrl_z); // one step for all three carets
    try s.waitForText("3 carets");
    try expectRow(&s, 0, "1 const std");
    try expectRow(&s, 2, "3 pub fn main");
    try s.send(key.ctrl_y);
    try expectRow(&s, 0, "1 xconst std");
    try expectRow(&s, 2, "3 xpub fn main");

    try s.send(key.escape); // back to one caret
    try s.send("y");
    try s.waitForText("3:3");
}

test "selection mode extends, and a text tool acts on the selection" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader ++ "v");
    try s.waitForText("SELECT");
    for (0..5) |_| try s.write(key.right);
    _ = try s.pump(150);
    try s.send(key.leader ++ "tcu");
    try expectRow(&s, 0, "1 CONST std");
    try s.send(key.leader ++ "tcl");
    try expectRow(&s, 0, "1 const std");

    try s.send(key.leader ++ "v"); // off again, and shift extends by itself
    try s.send(key.home);
    try s.send(key.shift_right ++ key.shift_right ++ key.shift_right);
    try s.send(key.leader ++ "tct");
    try expectRow(&s, 0, "1 Const std");
}

test "a sequence goes into each caret, and a recording runs again" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_alt_down ++ key.ctrl_alt_down);
    try s.waitForText("3 carets");
    try s.send(key.leader ++ "tnn");
    try expectRow(&s, 0, "1 1const std");
    try expectRow(&s, 1, "2 2");
    try expectRow(&s, 2, "3 3pub fn main");
    try s.send(key.ctrl_z);
    try s.send(key.leader ++ "tnl"); // letters this time
    try expectRow(&s, 0, "1 Aconst std");
    try expectRow(&s, 2, "3 Cpub fn main");
    try s.send(key.ctrl_z);
    try s.send(key.escape); // one caret again: the newest one, on line 3
    try s.send(key.up ++ key.up);
    try s.waitForText("1:1");

    try s.send(key.leader ++ "rr");
    try s.waitForText("REC");
    try s.send("z");
    try s.send(key.leader ++ "rs");
    try expectRow(&s, 0, "1 zconst std");
    try s.send(key.leader ++ "rp");
    try expectRow(&s, 0, "1 zzconst std");
    try std.testing.expect(!try s.screenHas("REC"));
}

test "the leader lists what can follow, a letter narrows it, and Esc leaves without doing anything" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader);
    try s.waitForText("LEADER");
    try std.testing.expect(try s.screenHas("Selection mode")); // from the editor's catalog
    try std.testing.expect(try s.screenHas("text >")); // a menu
    try std.testing.expect(try s.screenHas("search >")); // another
    try std.testing.expect(try s.screenHas("quit")); // the shell's own action, beside the editor's

    try s.send("t");
    try s.waitForText("sort lines >"); // the text menu: only what the new state shows
    try s.send("c");
    try s.waitForText("Upper case");
    try std.testing.expect(!try s.screenHas("sort lines"));

    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Upper case"));
    try std.testing.expect(!try s.screenHas("LEADER"));
    try expectRow(&s, 0, "1 const std = @import");

    try s.send(key.leader ++ "e" ++ key.backspace ++ "v"); // into edit, back up one level, then v: selection mode, from the top menu
    try s.waitForText("SELECT");
    try expectRow(&s, status_row, "1:1");
}

test "arrows and Enter walk the leader's menus, and run an action as its letter would" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_a ++ key.leader); // select all, then the leader
    try s.waitForText("Up/Down, Enter, Esc");
    try s.send(key.down ++ key.down ++ key.down ++ "\r"); // files, buffers, edit, text: Enter goes in
    try s.waitForText("Alt+K › text");
    try s.send("\r"); // the first row of text is case
    try s.waitForText("Upper case");
    try s.send("\r"); // its first row: upper case, on the selected text
    // (the leader's list is as tall as the top menu is long, so the text may have scrolled to keep the caret above it: look for the text, not for its first row)
    try s.waitForText("PUB FN MAIN");
    try std.testing.expect(!try s.screenHas("LEADER"));
}

test "Right goes into a menu and Left comes back to the one above" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader ++ key.right); // the first row is the files menu
    try s.waitForText("find file");
    try s.send(key.left); // back at the top: a letter there is the top menu's
    try s.send("b");
    try s.waitForText("buffers...");
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("LEADER"));
    try expectRow(&s, 0, "1 const std = @import");
}

test "an action that does not apply is not run, and an unknown letter leaves the chord" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader ++ "tcu"); // upper case, with nothing selected
    try expectRow(&s, 0, "1 const std");
    try std.testing.expect(!try s.screenHas("LEADER"));

    try s.send(key.leader ++ "z");
    try std.testing.expect(!try s.screenHas("LEADER"));
    try s.send("q"); // typed text again, not a chord
    try s.waitForText("1:2");
}

test "Ctrl+K is the leader too, and a shell action quits the editor" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_k);
    try s.waitForText("LEADER");
    try s.send("q");
    try std.testing.expectEqual(@as(u8, 0), try s.waitExit());
}

test "sorting orders the selected lines, and trimming takes trailing spaces off" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_a);
    try s.send(key.leader ++ "tsa");
    // the empty last line, after the final newline, is not part of a selection that ends where it starts
    try expectRow(&s, 1, "2     std.debug.print");
    try expectRow(&s, 2, "3 const std");
    try expectRow(&s, 3, "4 pub fn main() void {");
    try expectRow(&s, 4, "5 }");
    try s.send(key.ctrl_z);
    try expectRow(&s, 0, "1 const std");

    try s.send(key.escape); // the caret is where the selection ended: the end of the text
    try s.send(key.page_up ++ key.page_up); // a page up, and then to the very start
    try s.waitForText("1:1");
    try s.send(key.end ++ "  ");
    try waitForRow(&s, status_row, "1:30"); // 27 characters and two spaces
    try s.send(key.leader ++ "tt");
    try waitForRow(&s, status_row, "1:28"); // the caret goes back to where the line now ends
}

test "buffers: a new one, switching between them, each keeps its own text" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try std.testing.expect(try s.screenHas("sample.zig")); // the first buffer's name is in the status line

    try s.send(key.leader ++ "bc"); // a new buffer
    try s.waitForText("untitled");
    try s.waitForText("[2/2]");
    try s.send("hello");
    try expectRow(&s, 0, "1 hello");
    try std.testing.expect(try s.screenHas("untitled*")); // modified

    try s.send(key.leader ++ "bp"); // back to the first
    try waitForRow(&s, status_row, "sample.zig"); // the pane's bar says the name
    try waitForRow(&s, global_row, "[1/2]"); // the window's bar says the buffer's number
    try expectRow(&s, 0, "1 const std = @import");

    try s.send(key.leader ++ "bn");
    try s.waitForText("untitled*");
    try expectRow(&s, 0, "1 hello");
}

test "the buffer picker lists the most recently used first, and Enter switches, Esc leaves" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader ++ "bc");
    try s.send("x");
    try s.send(key.leader ++ "bb");
    try s.waitForText("Up/Down, Enter, Esc");
    try std.testing.expect(try s.screenHas("untitled *  1 lines  (current)")); // on top: the one in use
    try std.testing.expect(try s.screenHas("sample.zig  6 lines"));

    try s.send(key.escape); // leaves without switching
    try std.testing.expect(!try s.screenHas("Up/Down, Enter, Esc"));
    try std.testing.expect(try s.screenHas("untitled*"));

    try s.send(key.leader ++ "bb");
    try s.waitForText("Up/Down, Enter, Esc");
    try s.send("y"); // while the picker is open, typing is not editing
    try s.send("\r"); // Enter: the previous buffer is selected already
    try waitForRow(&s, status_row, "sample.zig");
    try waitForRow(&s, global_row, "[1/2]");
    try std.testing.expect(!try s.screenHas("Up/Down, Enter, Esc"));
    try expectRow(&s, 0, "1 const std = @import");
    try s.send(key.leader ++ "bn");
    try expectRow(&s, 0, "1 x"); // the other buffer has only what was typed before: no "y"
}

test "closing a buffer goes back to the other, and the last one is replaced by an empty one" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader ++ "bc");
    try s.waitForText("[2/2]");
    try s.send(key.leader ++ "bd");
    try s.waitForText("sample.zig");
    try std.testing.expect(!try s.screenHas("[")); // one buffer: no index in the status line

    try s.send(key.leader ++ "bd"); // the last one
    try s.waitForText("untitled");
    try expectRow(&s, 0, "1");
    try std.testing.expect(!try s.screenHas("const std"));
}

test "a click places the cursor and the wheel scrolls" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.click(20, 4));
    try s.waitForText("4:15");

    try s.send(key.wheel_down(10, 5));
    try s.waitForText("   4     std.debug.print"); // line 4 is now the first row
    try expectRow(&s, 0, "4     std.debug.print");
}

test "dragging selects, a double click selects the word, a triple click the line" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    // text starts at column 6; line 3 is "pub fn main() void {"
    try s.send("\x1b[<0;6;3M\x1b[<32;9;3M\x1b[<0;9;3m"); // press, drag three cells, release
    try s.send("\x03");
    try s.waitForText("copied 3 characters");
    try s.send(key.click(15, 3)); // inside "main"
    try s.send(key.click(15, 3));
    try s.send("\x03");
    try s.waitForText("copied 4 characters");
    try s.send(key.click(10, 3)); // another cell: the count starts over
    try s.send(key.click(10, 3));
    try s.send(key.click(10, 3));
    try s.send("\x03");
    try s.waitForText("copied 21 characters"); // the line and its newline
}

test "a release while the find prompt is open clears the drag, so the next drag has no stale press" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    // hold the button down in the text, open the prompt, and let go while it is open
    try s.send("\x1b[<0;6;3M"); // press on line 3, at the start of its text
    try s.send(key_ctrl_f);
    try s.waitForText("Find:");
    try s.send("\x1b[<0;6;3m"); // release: the prompt is modal, but the button still went up
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Find:"));

    // a press outside the text (the status bar) sets no anchor; a drag from there must do nothing
    try s.send("\x1b[<0;10;24M"); // press on the status bar
    try s.send("\x1b[<32;20;3M"); // drag into line 3
    try s.send("\x1b[<0;20;3m"); // release
    try s.send("\x03"); // Ctrl+C
    try s.waitForText("nothing selected to copy");
    try std.testing.expect(!try s.screenHas("copied"));
}

test "it follows a resize: the bars move to the new last rows" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.resize(10, 50);
    const deadline = Session.nowMs() + 5000;
    while (Session.nowMs() < deadline) {
        _ = try s.pump(100);
        const row = try s.rowText(8); // the pane's own bar, above the window's
        defer s.gpa.free(row);
        if (std.mem.indexOf(u8, row, "1:1") != null) break;
    } else return error.StatusNeverMoved;
    const old = try s.rowText(status_row);
    defer s.gpa.free(old);
    try std.testing.expectEqualStrings("", old);
    const old_global = try s.rowText(global_row);
    defer s.gpa.free(old_global);
    try std.testing.expectEqualStrings("", old_global);
}

// ---- files: the core's runtime, shown by the terminal ----

const key_ctrl_s = "\x13";
const key_ctrl_o = "\x0f";
const key_enter = "\r";
const key_tab = "\t";

/// A scratch directory holding the given files, and its absolute path (a sentinel string, for the child's chdir).
const Dir = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    fn init(files: []const [2][]const u8) !Dir {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        for (files) |f| {
            if (std.fs.path.dirname(f[0])) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = f[0], .data = f[1] });
        }
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(d: *Dir) void {
        std.testing.allocator.free(d.path);
        d.tmp.cleanup();
    }

    fn write(d: *Dir, name: []const u8, data: []const u8) !void {
        try d.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
    }

    fn read(d: *Dir, name: []const u8) ![]u8 {
        return d.tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1 << 20));
    }

    fn expectFile(d: *Dir, name: []const u8, want: []const u8) !void {
        const got = try d.read(name);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
};

/// Whether a recovery folder under `config/recovery` holds a complete entry (a `.zon` and its `.txt`) with exactly `want`.
/// The `.zon` is written after the text, so waiting for both is what says the copy is whole.
fn recoveryHas(d: *Dir, want: []const u8) !bool {
    var dir = d.tmp.dir.openDir(std.testing.io, "config/recovery", .{ .iterate = true }) catch return false;
    defer dir.close(std.testing.io);
    var walker = dir.walk(std.testing.allocator) catch return false;
    defer walker.deinit();
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zon")) continue;
        var namebuf: [24]u8 = undefined;
        const txt_name = std.fmt.bufPrint(&namebuf, "{s}.txt", .{entry.basename[0 .. entry.basename.len - 4]}) catch continue;
        const text = entry.dir.readFileAlloc(std.testing.io, txt_name, std.testing.allocator, .limited(1 << 20)) catch continue;
        defer std.testing.allocator.free(text);
        if (std.mem.eql(u8, text, want)) return true;
    }
    return false;
}

/// Runs `git` with `argv` in `dir`. These tests need a real git; when it cannot run (no git, a refusing configuration) the test is skipped.
fn git(dir: []const u8, argv: []const []const u8) !void {
    var full: [16][]const u8 = undefined;
    full[0] = "git";
    @memcpy(full[1 .. 1 + argv.len], argv);
    const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = full[0 .. 1 + argv.len], .cwd = .{ .path = dir } }) catch return error.SkipZigTest;
    defer std.testing.allocator.free(res.stdout);
    defer std.testing.allocator.free(res.stderr);
    switch (res.term) {
        .exited => |c| if (c != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
}

test "files on the command line are opened, and Ctrl+S saves them" {
    var d = try Dir.init(&.{.{ "a.txt", "hello from a" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.waitForText("a.txt");
    try expectRow(&s, 0, "1 hello from a");
    try std.testing.expect(!try s.screenHas("untitled"));

    try s.send("X");
    try s.waitForText("a.txt*");
    try s.send(key_ctrl_s);
    try s.waitForText("saved a.txt");
    try d.expectFile("a.txt", "Xhello from a");
    try std.testing.expect(!try s.screenHas("a.txt*"));
}

test "Alt+K f b: the file picker filters, goes into directories, opens a file, and Esc leaves" {
    var d = try Dir.init(&.{ .{ "alpha.txt", "ALPHA" }, .{ "beta.txt", "BETA" } });
    defer d.deinit();
    try d.tmp.dir.createDir(std.testing.io, "sub", .default_dir);
    try d.write("sub/inner.txt", "INNER");
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"alpha.txt"});
    defer s.deinit();
    try s.waitForText("alpha.txt");

    try s.send(key.leader ++ "fb");
    try s.waitForText("Open  ./");
    try std.testing.expect(try s.screenHas("beta.txt"));
    try std.testing.expect(try s.screenHas("sub/"));
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Open  ./"));

    // filter, then Enter opens the match
    try s.send(key.leader ++ "fb");
    try s.send("bet");
    try s.waitForText("Open  ./  bet");
    try std.testing.expect(!try s.screenHas("sub/")); // filtered out
    try s.send(key_enter);
    try s.waitForText("beta.txt");
    try expectRow(&s, 0, "1 BETA");

    // into a directory, and up again with Backspace
    try s.send(key_ctrl_o);
    try s.send("sub");
    try s.send(key_enter);
    try s.waitForText("Open  sub/");
    try std.testing.expect(try s.screenHas("inner.txt"));
    try s.send(key.backspace);
    try s.waitForText("Open  ./");
    try s.send("inn"); // nothing here matches: Enter names a new file
    try s.send(key_enter);
    try s.waitForText("inn"); // a new, empty buffer for ./inn
    try expectRow(&s, 0, "1");
}

test "a change on disk is loaded into a clean buffer by itself" {
    var d = try Dir.init(&.{.{ "a.txt", "one" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.waitForText("1 one");
    try d.write("a.txt", "two, from outside");
    try s.waitForText("1 two, from outside");
    try s.waitForText("a.txt reloaded from disk");
}

test "a change on disk under unsaved edits is a conflict: save refuses, save over does it" {
    var d = try Dir.init(&.{.{ "a.txt", "one" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.waitForText("1 one");
    try s.send("mine ");
    try d.write("a.txt", "someone else's text");
    try s.waitForText("[CHANGED ON DISK]");
    try expectRow(&s, 0, "1 mine one"); // the buffer was left alone

    try s.send(key_ctrl_s);
    try s.waitForText("save failed");
    try d.expectFile("a.txt", "someone else's text");

    try s.send(key.leader ++ "fo");
    try s.waitForText("saved a.txt");
    try d.expectFile("a.txt", "mine one");
    try std.testing.expect(!try s.screenHas("[CHANGED ON DISK]"));
}

test "Save as asks for a name in a prompt, and the buffer becomes that file" {
    var d = try Dir.init(&.{});
    defer d.deinit();
    // the startup buffer is empty and has no file: Ctrl+S has nowhere to write until Save as names it
    var s = try Session.startInUntitled(std.testing.allocator, 24, 80, d.path);
    defer s.deinit();
    try s.send("text");
    try s.send(key_ctrl_s); // the buffer has no file: nowhere to write
    try s.waitForText("the buffer has no file");
    try s.send(key.leader ++ "fa");
    try s.waitForText("Save as:");
    try s.send("notes.txt");
    try s.waitForText("Save as: notes.txt");
    try s.send(key_enter);
    try s.waitForText("saved notes.txt");
    try d.expectFile("notes.txt", "text");
}

test "quitting with unsaved changes asks: Esc stays, d discards and quits" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send("x");
    try s.send(key.ctrl_q);
    try s.waitForText("s save, d discard, Esc cancel");
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Esc cancel"));
    try s.send(key.leader ++ "bd"); // closing asks the same
    try s.waitForText("s save, d discard, Esc cancel");
    try s.send(key.escape);
    try s.send(key.ctrl_q);
    try s.waitForText("s save, d discard, Esc cancel");
    try s.send("d");
    try std.testing.expectEqual(@as(u8, 0), try s.waitExit());
}

test "a file that is not text is refused with a message, and nothing opens" {
    var d = try Dir.init(&.{.{ "bin.dat", "ok\x00\xfe" }});
    defer d.deinit();
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"bin.dat"}, "the file is binary", null);
    defer s.deinit();
    try std.testing.expect(try s.screenHas("untitled")); // the first, empty buffer is all there is
}

test "tabs are drawn as spaces to the next stop, and a click lands by display cell, on either half of a wide character" {
    var d = try Dir.init(&.{.{ "t.txt", "a\tb\n日本x\nlast" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"t.txt"});
    defer s.deinit();
    try s.waitForText("a   b"); // a, a tab that reaches cell 4, then b

    // the text starts at column 6 (five of gutter, 1-based): cell 2 is column 8 and the left half of 本, cell 3 its right half
    try s.send(key.click(8, 2));
    try s.waitForText("2:2"); // before 本: one character in
    try s.send(key.click(9, 2));
    try s.waitForText("2:3"); // after 本
    // vertical moves keep the cell: down from after 本 (cell 4) to a line where cell 4 is the end of "last"
    try s.send(key.down);
    try s.waitForText("3:5");
    // a click on the tab's right half goes after it: cell 3 of line 1 is column 9
    try s.send(key.click(9, 1));
    try s.waitForText("1:3");
}

test "Konsole's Tab with associated text inserts, and Shift+Tab outdents" {
    var d = try Dir.init(&.{.{ "t.txt", "        abc\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"t.txt"});
    defer s.deinit();

    // Konsole's kitty protocol includes the text as well as the key code.
    try s.send("\x1b[9;1;9u");
    try s.waitForText("1:5");
    try expectRow(&s, 0, "            abc");

    try s.send("\x1b[9;2;9u");
    try s.waitForText("1:1");
    try expectRow(&s, 0, "        abc");
    try std.testing.expect(!try s.rowHas(0, "            abc"));
}

test "copy and paste go through the editor's register, and cut leaves the rest" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_a); // select all
    try s.send("\x03"); // Ctrl+C
    try s.waitForText("copied 94 characters");
    try s.send(key.right); // the selection collapses to its end
    try s.send("\x16"); // Ctrl+V: the whole text again, after itself
    try s.waitForText("11 lines");
    try s.send(key.ctrl_z); // one paste, one undo step
    try s.waitForText("6 lines");

    try s.send(key.ctrl_a);
    try s.send("\x18"); // Ctrl+X
    try s.waitForText("cut 94 characters");
    try expectRow(&s, 0, "1");
    try std.testing.expect(!try s.screenHas("const std"));
    try s.send("\x16"); // the cut text comes back
    try s.waitForText("6 lines");
}

test "a bracketed paste is one piece: its lines come in whole, and one undo takes them all back" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_a);
    try s.send("\x18"); // an empty buffer
    try s.waitForText("cut 94 characters");
    try s.send("\x1b[200~alpha\nbeta\x1b[201~");
    try s.waitForText("2 lines");
    try expectRow(&s, 0, "1 alpha");
    try expectRow(&s, 1, "2 beta");
    try s.send(key.ctrl_z);
    try s.waitForText("1 lines");
    try std.testing.expect(!try s.screenHas("alpha"));
}

test "the leader's edit menu copies and pastes too" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_a);
    try s.send(key.leader ++ "ec");
    try s.waitForText("copied 94 characters");
    try s.send(key.leader ++ "ev"); // over the selection: the text replaces itself
    try s.waitForText("6:1"); // the caret is after the pasted text, which ends in a newline
    try s.waitForText("6 lines");
    try expectRow(&s, 0, "1 const std");
}

test "the system clipboard menu writes the terminal's clipboard and asks it for a paste" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.ctrl_a);
    try s.send(key.leader ++ "esc"); // copy to the system clipboard
    try s.waitForText("copied 94 characters to the system clipboard");
    // the terminal was sent an OSC 52 write
    try std.testing.expect(std.mem.indexOf(u8, s.out.items, "\x1b]52;c;") != null);

    try s.send(key.ctrl_a);
    try s.send(key.leader ++ "esx"); // cut to it: the buffer is empty
    try s.waitForText("cut 94 characters to the system clipboard");

    try s.send(key.leader ++ "esv"); // paste from it: the editor asks, and the terminal answers
    try s.waitForText("asked for the system clipboard");
    try std.testing.expect(std.mem.indexOf(u8, s.out.items, "\x1b]52;c;?") != null);
    try s.send("\x1b]52;c;aGVsbG8=\x1b\\"); // what a terminal replies with: "hello"
    try s.waitForText("1 lines");
    try expectRow(&s, 0, "1 hello");
}

test "the chrome is plain until the terminal says its colours, then it is tinted from them" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    // The editor asks the terminal for its foreground and background (OSC 10 and 11) while starting.
    try std.testing.expect(std.mem.indexOf(u8, s.out.items, "\x1b]10;?") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.out.items, "\x1b]11;?") != null);
    // Nothing answered: plain, like vi. The status bar is reverse video and no colour is sent for a surface.
    try std.testing.expect(std.mem.indexOf(u8, s.out.items, "\x1b[7m") != null);
    try std.testing.expect(!hasTruecolorBackground(s.out.items));

    const mark = s.out.items.len;
    try s.send("\x1b]10;rgb:6565/7b7b/8383\x1b\\"); // solarized light's foreground
    try s.send("\x1b]11;rgb:fdfd/f6f6/e3e3\x1b\\"); // and its cream background
    try s.send("x"); // anything that makes a frame
    var waited: usize = 0;
    while (!hasTruecolorBackground(s.out.items[mark..]) and waited < 30) : (waited += 1) _ = try s.pump(100);
    try std.testing.expect(hasTruecolorBackground(s.out.items[mark..])); // the status bar is a tint now
}

/// Waits (up to `ms`) until the editor's output so far contains `needle`: the syntax is parsed on the editor's own tick, after the first frame.
fn waitForOutput(s: *Session, needle: []const u8, ms: usize) !bool {
    var waited: usize = 0;
    while (std.mem.indexOf(u8, s.out.items, needle) == null and waited < ms / 100) : (waited += 1) _ = try s.pump(100);
    return std.mem.indexOf(u8, s.out.items, needle) != null;
}

test "LCOD_SYNTAX picks the syntax colours; the default is quiet, and none sends no hue for the code" {
    // `const` is a keyword (red in variant 1), the string is green. (A real .zig file: only a named file is parsed for syntax.)
    var d = try Dir.init(&.{.{ "a.zig", "const x = \"s\";\n" }});
    defer d.deinit();

    var def = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer def.deinit();
    try std.testing.expect(try waitForOutput(&def, "\x1b[31m", 5000));
    try std.testing.expect(try waitForOutput(&def, "\x1b[32m", 5000));

    var blue = try Session.startWithEnv(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", null, .{ "LCOD_SYNTAX", "quiet:2" });
    defer blue.deinit(); // variant 2: the keyword is blue
    try std.testing.expect(try waitForOutput(&blue, "\x1b[34m", 5000));

    var none = try Session.startWithEnv(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", null, .{ "LCOD_SYNTAX", "none" });
    defer none.deinit();
    _ = try none.pump(1500); // long enough for the parse the other two waited for
    for ([_][]const u8{ "\x1b[31m", "\x1b[35m", "\x1b[32m", "\x1b[33m", "\x1b[34m", "\x1b[36m" }) |hue| {
        try std.testing.expect(std.mem.indexOf(u8, none.out.items, hue) == null);
    }
}

test "the settings file sets the syntax colours; a bad one is one message at startup and the defaults" {
    var d = try Dir.init(&.{
        .{ "a.zig", "const x = \"s\";\n" },
        .{ "good.zon", ".{ .syntax = \"quiet:2\" }" }, // variant 2: the keyword is blue (the default's is red)
        .{ "bad.zon", ".{ .syntax = \"quiet:2\", .tab_witdh = 2 }" },
    });
    defer d.deinit();
    const good = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/good.zon", .{d.path}, 0);
    defer std.testing.allocator.free(good);
    const bad = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/bad.zon", .{d.path}, 0);
    defer std.testing.allocator.free(bad);

    var s = try Session.startWithEnv(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", null, .{ "LCOD_CONFIG", good });
    defer s.deinit();
    try std.testing.expect(try waitForOutput(&s, "\x1b[34m", 5000));
    try std.testing.expect(std.mem.indexOf(u8, s.out.items, "settings.zon") == null); // a good file says nothing

    var b = try Session.startWithEnv(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", null, .{ "LCOD_CONFIG", bad });
    defer b.deinit();
    try b.waitForText("tab_witdh"); // the problem is named on the status line
    _ = try b.pump(1500); // long enough for the parse
    try std.testing.expect(std.mem.indexOf(u8, b.out.items, "\x1b[34m") == null); // none of the file applied: the keyword is not blue
}

test "a file with bytes that are not UTF-8 opens, shows each as one replacement character, and saves them back exactly" {
    var d = try Dir.init(&.{ .{ "a.txt", "a\xffb\n\x1bc\n" }, .{ "bin", "x\x00y\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.waitForText("a\u{fffd}b");
    try s.waitForText("\u{fffd}c"); // the escape character is not sent to the terminal either
    try std.testing.expect(!try s.screenHas("\x1b[")); // (the screen is what the terminal shows: no stray sequence in a cell)
    try s.send("x");
    try s.send(key_ctrl_s);
    try s.waitForText("saved");
    const got = try d.read("a.txt");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, "xa\xffb\n\x1bc\n", got);

    var b = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"bin"});
    defer b.deinit();
    try b.waitForText("the file is binary"); // refused, and the reason is said
}

test "the settings file's bindings add leader chords; a bad one is named on the status line and the rest still work" {
    var d = try Dir.init(&.{
        .{ "a.txt", "hello\n" },
        .{ "good.zon", ".{ .bindings = .{ .{ .chord = \"xu\", .action = \"text.upper\" } } }" },
        .{ "mixed.zon", ".{ .bindings = .{ .{ .chord = \"xu\", .action = \"text.upper\" }, .{ .chord = \"xq\", .action = \"no.such.action\" } } }" },
    });
    defer d.deinit();
    const good = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/good.zon", .{d.path}, 0);
    defer std.testing.allocator.free(good);
    const mixed = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/mixed.zon", .{d.path}, 0);
    defer std.testing.allocator.free(mixed);

    var s = try Session.startWithEnv(std.testing.allocator, 24, 80, d.path, &.{"a.txt"}, "1:1", null, .{ "LCOD_CONFIG", good });
    defer s.deinit();
    try s.send(key.ctrl_a);
    try s.send(key.leader);
    try s.waitForText("x"); // the new entry is in the which-key list
    try s.send("xu");
    try s.waitForText("HELLO");

    var m = try Session.startWithEnv(std.testing.allocator, 24, 80, d.path, &.{"a.txt"}, "1:1", null, .{ "LCOD_CONFIG", mixed });
    defer m.deinit();
    try m.waitForText("no.such.action"); // the problem is named
    try m.send(key.ctrl_a);
    try m.send(key.leader ++ "xu");
    try m.waitForText("HELLO"); // the good entry applied anyway
}

test "Alt+K l s opens the syntax picker, and choosing a style applies it" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader ++ "ls");
    try s.waitForText("Syntax");
    try s.waitForText("(current)");
    try s.waitForText("keyword red, string green, number magenta");
    try s.send("rich:3");
    try s.waitForText("keyword yellow, string green, number magenta, function blue");
    try s.send("\r");
    try s.waitForText("syntax colours: rich:3");
    try std.testing.expect(!try s.screenHas("(current)")); // the picker is closed
}

test "the command palette cycles the syntax style and the status bar says what it is" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send("\x1bOP"); // F1
    try s.waitForText("Up/Down, Enter, Esc");
    try s.send("syntax colours: next density");
    try s.send("\r");
    try s.waitForText("syntax colours: rich:1");
}

/// Whether the terminal was sent a 24-bit background colour (`ESC[48;2;r;g;bm` or `ESC[48:2::r:g:bm`).
fn hasTruecolorBackground(out: []const u8) bool {
    return std.mem.indexOf(u8, out, "48;2;") != null or std.mem.indexOf(u8, out, "48:2:") != null;
}

const key_ctrl_f = "\x06";
const key_ctrl_r = "\x12";
const key_f3 = "\x1bOR";
const key_shift_f3 = "\x1b[1;2R";

test "Ctrl+F searches as it is typed, Enter and F3 step through the matches, and Esc ends the search" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key_ctrl_f);
    try s.waitForText("Find:");
    try s.send("std"); // three: `std` twice on the first line, and `std.debug` on the fourth
    try s.waitForText("Find 1/3: std");
    try s.send(key_enter); // the bar stays and steps
    try s.waitForText("Find 2/3: std");
    try s.send("\x1bc"); // Alt+C: match case, which changes nothing here
    try s.waitForText("Find Aa 2/3: std");
    try s.send(key.escape); // closes the bar; the matches stay
    try s.waitForText("find 2/3");
    try s.send(key_f3);
    try s.waitForText("find 3/3");
    try s.send(key_f3); // around
    try s.waitForText("find 1/3");
    try s.send(key_shift_f3); // and back
    try s.waitForText("find 3/3");
    try s.send(key.escape); // ends the search first
    try std.testing.expect(!try s.screenHas("find 3/3"));
    try waitForRow(&s, status_row, "4:"); // the caret was left on the last match
}

test "Alt+R makes the find bar a regular expression: \\d+ matches the numbers and the title says so" {
    var d = try Dir.init(&.{.{ "a.txt", "one 1\nthree 333\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.waitForText("1 one 1");

    try s.send(key_ctrl_f);
    try s.waitForText("Find:");
    try s.send("\x1br"); // Alt+R: the query is a pattern now
    try s.waitForText("Find .*:");
    try s.send("\\d+"); // a literal backslash; only a pattern makes it a digit run
    try s.waitForText("Find .* 1/2"); // the two runs, "1" and "333"
}

test "replace and replace all take their text from a prompt" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key_ctrl_r); // no search yet
    try s.waitForText("search first");
    try s.send(key_ctrl_f);
    try s.send("std");
    try s.waitForText("Find 1/3: std");
    try s.send(key.escape);
    try s.send(key_ctrl_r);
    try s.waitForText("Replace with:");
    try s.send("lib");
    try s.send(key_enter);
    try s.waitForText("replaced one; 2 left");
    try expectRow(&s, 0, "const lib = @import(\"std\");");
    try s.send(key.leader ++ "sa"); // replace all
    try s.waitForText("Replace all with:");
    try s.send("Z");
    try s.send(key_enter);
    try s.waitForText("replaced 2 matches");
    try expectRow(&s, 0, "const lib = @import(\"Z\");");
    try expectRow(&s, 3, "Z.debug.print");
    try s.send(key.ctrl_z); // one undo step for all of it
    try s.waitForText(" lines");
    try expectRow(&s, 0, "const lib = @import(\"std\");");
}

test "the search menu under the leader finds, steps and clears" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader ++ "sf");
    try s.waitForText("Find:");
    try s.send("main");
    try s.waitForText("Find 1/1: main");
    try s.send(key.escape);
    try s.send(key.leader ++ "sn");
    try s.waitForText("find 1/1");
    try s.send(key.leader ++ "sc");
    try std.testing.expect(!try s.screenHas("find 1/1"));
}

test "Alt+K s s searches in files, lists the matching lines, and Enter opens the file at its line" {
    var d = try Dir.init(&.{ .{ "a.txt", "one\nfind me\nthree\n" }, .{ "b.txt", "x\nfind me too\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{});
    defer s.deinit();

    try s.send(key.leader ++ "ss");
    try s.waitForText("Search in files:");
    try s.send("find me");
    try s.waitForText("Search in files: find me");
    try s.send(key_enter);
    try s.waitForText("a.txt:2"); // one-based line, as the label shows it
    try s.waitForText("b.txt:2");
    // the list is a fixed twelve rows and a header tall, down to the row above the window's bar (header at row 10, hits from row 11), not as tall as its hits
    try expectRow(&s, 11, "a.txt:2");
    try expectRow(&s, 12, "b.txt:2");

    try s.send(key_enter); // the first hit: a.txt, line 2
    try s.waitForText("2 find me"); // the file is open (the list's rows say `find me` too, but not with a line number first)
    try expectRow(&s, 1, "2 find me");
}

test "a list of places stays open after Enter, and the line it opened is not under the list" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    for (1..81) |n| {
        if (n == 50 or n == 70) {
            try body.print(std.testing.allocator, "row {d} needle\n", .{n});
        } else try body.print(std.testing.allocator, "row {d}\n", .{n});
    }
    var d = try Dir.init(&.{.{ "long.txt", body.items }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{});
    defer s.deinit();

    try s.send(key.leader ++ "ss");
    try s.waitForText("Search in files:");
    try s.send("needle");
    try s.send(key_enter);
    try s.waitForText("long.txt:50");
    try s.waitForText("long.txt:70");
    try s.send(key_enter); // the first hit, line 50
    try waitForRow(&s, 9, "row 50 needle"); // the last row above the list (the pane's bar, with the place, is under the list)
    try std.testing.expect(try s.screenHas("long.txt:70")); // the list is still there: no search to redo
    // the list covers the bottom thirteen rows, the lowest pane's bar included (rows 10 to 22): the opened line is above it
    var seen_above = false;
    for (0..10) |row| {
        if (try s.rowHas(row, "row 50 needle")) seen_above = true;
    }
    try std.testing.expect(seen_above);

    try s.send(key.down);
    try s.send(key_enter); // the second hit, line 70, from the same list
    try waitForRow(&s, 9, "row 70 needle");
    try std.testing.expect(try s.screenHas("long.txt:50"));
    seen_above = false;
    for (0..11) |row| {
        if (try s.rowHas(row, "row 70 needle")) seen_above = true;
    }
    try std.testing.expect(seen_above);

    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("long.txt:50")); // Esc closes it
}

test "Tab on a row of the buffer list opens its actions; Esc goes back to the list; Enter on Copy path says so; the list stays" {
    var d = try Dir.init(&.{ .{ "a.txt", "alpha\n" }, .{ "b.txt", "beta\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{ "a.txt", "b.txt" });
    defer s.deinit();
    try s.send(key.leader ++ "bb");
    try s.waitForText("Up/Down, Enter, Esc");
    try s.send(key_tab);
    try s.waitForText("Close buffer");
    try std.testing.expect(try s.screenHas("Copy path"));
    try std.testing.expect(try s.screenHas("Copy relative path"));
    try s.send(key.escape); // back to the list, which is still there
    try s.waitForText("lines");
    try std.testing.expect(!try s.screenHas("Copy relative path"));
    try s.send(key_tab);
    try s.waitForText("Copy path");
    try s.send(key.down);
    try s.send(key_enter); // Copy path
    try s.waitForText("copied path");
    try std.testing.expect(try s.screenHas("lines")); // the buffer list is still open
    try s.send(key_tab);
    try s.waitForText("Copy name");
    try s.send("w"); // a letter does it at once
    try s.waitForText("copied name");
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Up/Down, Enter, Esc"));
}

test "Alt+K l l lists the languages; typing narrows them; Tab offers the health check, Enter runs it, Esc goes back, Esc closes" {
    var d = try Dir.init(&.{.{ "a.txt", "alpha\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.send(key.leader ++ "ll");
    try s.waitForText("Languages");
    try std.testing.expect(try s.screenHas("Zig")); // the first rows of the table
    try std.testing.expect(try s.screenHas("highlighting only")); // JSON has no server: said as such, not as missing
    try s.send("sql"); // narrow the list to the SQL row
    try s.waitForText("SQL");
    try std.testing.expect(!try s.screenHas("Zig"));
    try s.send(key_tab);
    try s.waitForText("Check health");
    try std.testing.expect(!try s.screenHas("Copy server command")); // SQL has no server command and no hint
    try s.send(key_enter); // Check health
    try s.waitForText("syntax: built in");
    try std.testing.expect(try s.screenHas("SQL: health"));
    try s.send(key.escape); // back to the languages
    try s.waitForText("highlighting only");
    try std.testing.expect(!try s.screenHas("syntax: built in"));
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Languages"));
}

test "Alt+K f e lists the recent files, Enter opens one and closes the list" {
    var d = try Dir.init(&.{ .{ "a.txt", "alpha\n" }, .{ "b.txt", "beta\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{ "a.txt", "b.txt" });
    defer s.deinit();
    try s.send(key.leader ++ "fe");
    try s.waitForText("Recent files");
    try std.testing.expect(try s.screenHas("b.txt"));
    try std.testing.expect(try s.screenHas("a.txt"));
    try s.send(key.down);
    try s.send(key_enter);
    try s.waitForText("1 alpha");
    try std.testing.expect(!try s.screenHas("Recent files"));
}

test "Alt+K s l shows the last list of places again after Esc closed it" {
    var d = try Dir.init(&.{.{ "a.txt", "one\nfind me\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{});
    defer s.deinit();
    try s.send(key.leader ++ "ss");
    try s.waitForText("Search in files:");
    try s.send("find me");
    try s.send(key_enter);
    try s.waitForText("a.txt:2");
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("a.txt:2"));
    try s.send(key.leader ++ "sl");
    try s.waitForText("a.txt:2"); // no search to redo
}

/// Whether the terminal was told to use foreground colour `idx` (0 to 7) in some form: `ESC[3Nm`, or the 256-colour forms.
fn setsForeground(out: []const u8, comptime idx: u8) bool {
    const n = std.fmt.comptimePrint("{d}", .{idx});
    return std.mem.indexOf(u8, out, "[3" ++ n ++ "m") != null or std.mem.indexOf(u8, out, "38:5:" ++ n) != null or
        std.mem.indexOf(u8, out, "38;5;" ++ n ++ "m") != null;
}

test "a .zig file is coloured by tree-sitter in the terminal, and a .txt file is not" {
    var d = try Dir.init(&.{ .{ "a.zig", "const x = 42; // hi\n" }, .{ "b.txt", "const x = 42; // hi\n" } });
    defer d.deinit();
    {
        var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
        defer s.deinit();
        try s.waitForText("1 const x = 42;");
        // the colours may come in a later frame than the text: wait for them (keyword 1, number 5)
        const deadline = Session.nowMs() + 5000;
        while (!(setsForeground(s.out.items, 1) and setsForeground(s.out.items, 5))) {
            if (Session.nowMs() > deadline) {
                s.dump();
                return error.NoColoursSent;
            }
            _ = try s.pump(100);
        }
    }
    {
        var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"b.txt"});
        defer s.deinit();
        try s.waitForText("1 const x = 42;");
        _ = try s.pump(1200); // long enough for the colours to have come, were there any
        try std.testing.expect(!setsForeground(s.out.items, 1) and !setsForeground(s.out.items, 5));
    }
}

test "a language server's diagnostic is underlined in the terminal and told in words under the caret" {
    var d = try Dir.init(&.{.{ "a.zig", "const x = 1;\nconst y = ERROR;\n" }});
    defer d.deinit();
    // the fake server, by an absolute path: the editor starts it in the project's directory
    const cwd = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const fake = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ cwd, std.mem.span(fake_lsp_path) });
    defer std.testing.allocator.free(fake);
    const fake_z = try std.testing.allocator.dupeSentinel(u8, fake, 0);
    defer std.testing.allocator.free(fake_z);

    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake_z);
    defer s.deinit();
    // the caret on ERROR: the second line, text from column 6 (five of gutter), ERROR at cell 10 to 15
    try s.send(key.click(18, 2));
    try s.waitForText("error: fake error: found ERROR");
    // off it, the words are gone
    try s.send(key.click(8, 1));
    try s.waitForText("1:3");
    try std.testing.expect(!try s.screenHas("fake error"));
}

test "Alt+K l x lists the server's code actions; Enter applies the chosen one, Esc applies none" {
    var d = try Dir.init(&.{.{ "a.zig", "const a = 1;   \nconst b = 2;  \n" }});
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();
    // the server needs a moment to start, so ask until the list is there
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("Code actions")) {
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.NoCodeActionList;
        }
        try s.send(key.leader ++ "lx");
        _ = try s.pump(300);
    }
    try s.waitForText("Remove trailing whitespace on line 1");
    try s.waitForText("Remove all trailing whitespace");
    try std.testing.expect(!try s.screenHas("Run the formatter")); // a command-only action is not offered
    try s.send(key.escape);
    try s.send(key.end);
    try waitForRow(&s, status_row, "1:16"); // nothing was applied: the line is still 15 bytes and the blanks
    // again, and take the second: every line is trimmed
    try s.send(key.leader ++ "lx");
    try s.waitForText("Remove all trailing whitespace");
    try s.send(key.down);
    try s.send("\r");
    try s.send(key.end);
    try waitForRow(&s, status_row, "1:13"); // "const a = 1;"
}

test "a .zig file without a language server configured is edited as usual (they are off in these sessions)" {
    var d = try Dir.init(&.{.{ "a.zig", "const y = ERROR;\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.click(18, 1));
    _ = try s.pump(600);
    try std.testing.expect(!try s.screenHas("fake error"));
}

/// The path of the fake language server as the editor is told it (absolute: it is started in the project's directory).
fn fakeServerPath(gpa: std.mem.Allocator) ![:0]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    const fake = try std.fs.path.resolveAlloc(gpa, &.{ cwd, std.mem.span(fake_lsp_path) });
    defer gpa.free(fake);
    return gpa.dupeSentinel(u8, fake, 0);
}

test "Ctrl+Space opens the completion list under the word; Down and Enter put one in; Esc closes it" {
    var d = try Dir.init(&.{.{ "a.zig", "const x = al\n" }});
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();
    try s.send(key.end);
    // the server needs a moment to start, so ask until the list is there
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("saw: const x = al")) {
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.NoCompletionList;
        }
        try s.send("\x00"); // Ctrl+Space: a terminal sends NUL
        _ = try s.pump(300);
    }
    // under the word: the text starts at column 5 (the gutter) and `al` at cell 10, so the box is at column 15, one row below the line
    const first = try s.rowText(1);
    defer s.gpa.free(first);
    try std.testing.expect(std.mem.startsWith(u8, first[15..], " alpha  saw: const x = al"));
    const second = try s.rowText(2);
    defer s.gpa.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second[15..], " alphabet"));
    try expectRow(&s, 0, "1 const x = al"); // the code is still there above it

    try s.send(key.down); // alphabet
    try s.send("\r");
    try s.waitForText("const x = alphabet");
    try std.testing.expect(!try s.screenHas("saw:")); // the list closed

    // Esc closes the list without touching the text
    var t = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer t.deinit();
    try t.send(key.end);
    const deadline2 = Session.nowMs() + 8000;
    while (!try t.screenHas("saw: const x = al")) {
        if (Session.nowMs() > deadline2) return error.NoCompletionList;
        try t.send("\x00");
        _ = try t.pump(300);
    }
    try t.send(key.escape);
    try t.waitForText(" lines");
    try std.testing.expect(!try t.screenHas("saw:"));
}

test "typing narrows the list, and the chord Alt+K l c asks too" {
    var d = try Dir.init(&.{.{ "a.zig", "const x = al\n" }});
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();
    try s.send(key.end);
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("saw: const x = al")) {
        if (Session.nowMs() > deadline) return error.NoCompletionList;
        try s.send(key.leader ++ "lc"); // the same request, through the leader's language menu
        _ = try s.pump(300);
    }
    try s.send("phabe"); // `alphabe`: only alphabet is left
    try s.waitForText("const x = alphabe");
    const row = try s.rowText(1);
    defer s.gpa.free(row);
    try std.testing.expect(std.mem.startsWith(u8, row[15..], " alphabet"));
    try std.testing.expect(!try s.screenHas("saw:")); // alpha, whose detail it was, is out
}

test "Ctrl+Space with no language server says so" {
    var s = try Session.start(std.testing.allocator, 24, 80); // servers are off in these sessions
    defer s.deinit();
    try s.send("\x00");
    try s.waitForText("no completion here");
}

test "debugging in the terminal: F9 puts a dot in the gutter, F5 runs to it and marks the line, F10 steps, F5 runs on to the end" {
    var d = try Dir.init(&.{.{ "a.zig", "one\ntwo\nthree\nfour\nfive\n" }});
    defer d.deinit();
    try d.tmp.dir.createDir(std.testing.io, ".lcod", .default_dir);
    try d.write(".lcod/launch.zon", ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\" } } }");
    const cwd = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const fake = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ cwd, std.mem.span(fake_dap_path) });
    defer std.testing.allocator.free(fake);
    const fake_z = try std.testing.allocator.dupeSentinel(u8, fake, 0);
    defer std.testing.allocator.free(fake_z);
    _ = setenv("LCOD_DAP", fake_z, 1); // the editor starts the fake adapter as `lldb-dap`
    defer _ = unsetenv("LCOD_DAP");

    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.down ++ key.down); // line 3
    try s.send(key.f9);
    try expectRow(&s, 2, "\u{25cf}"); // the dot, in the first column of that row
    const dotted = try s.rowText(2);
    defer s.gpa.free(dotted);
    try std.testing.expect(std.mem.startsWith(u8, dotted, "\u{25cf}"));
    const plain = try s.rowText(1);
    defer s.gpa.free(plain);
    try std.testing.expect(!std.mem.startsWith(u8, plain, "\u{25cf}"));

    try s.send(key.f5);
    try s.waitForText("stopped at breakpoint in main (a.zig:3)"); // the status line
    const stopped = try s.rowText(2);
    defer s.gpa.free(stopped);
    try std.testing.expect(std.mem.startsWith(u8, stopped, "\u{25b6}")); // the marker replaces the dot

    try s.send(key.f10); // step over: the fake goes to the next line
    try s.waitForText("a.zig:4");
    const stepped = try s.rowText(3);
    defer s.gpa.free(stepped);
    try std.testing.expect(std.mem.startsWith(u8, stepped, "\u{25b6}"));
    const left = try s.rowText(2);
    defer s.gpa.free(left);
    try std.testing.expect(std.mem.startsWith(u8, left, "\u{25cf}")); // the dot is back where it was stopped

    try s.send(key.f5); // no breakpoint after line 3: the program ends
    try s.waitForText("exited with code 0");
    try std.testing.expect(!try s.screenHas("\u{25b6}"));
}

test "the debug pane: a stop opens the bottom dock with the stack; Alt+Down focuses it, Tab shows the variables, a adds a watch, Shift+F5 closes it" {
    var d = try Dir.init(&.{.{ "a.zig", "one\ntwo\nthree\nfour\nfive\n" }});
    defer d.deinit();
    try d.tmp.dir.createDir(std.testing.io, ".lcod", .default_dir);
    try d.write(".lcod/launch.zon", ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\" } } }");
    const cwd = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const fake = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ cwd, std.mem.span(fake_dap_path) });
    defer std.testing.allocator.free(fake);
    const fake_z = try std.testing.allocator.dupeSentinel(u8, fake, 0);
    defer std.testing.allocator.free(fake_z);
    _ = setenv("LCOD_DAP", fake_z, 1);
    defer _ = unsetenv("LCOD_DAP");

    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.down ++ key.down);
    try s.send(key.f9);
    try s.send(key.f5);
    try s.waitForText("Variables"); // the tabs of the pane, in the dock the session opened
    try s.waitForText("main  a.zig:3");
    try s.waitForText("outer  a.zig:2");
    try s.send(key.alt_down); // the focus goes to the dock
    try s.send(key.tab);
    try s.waitForText("- Locals");
    try s.waitForText("x = 5  i32");
    try s.send("a");
    try s.waitForText("Watch expression");
    try s.send("x\r");
    try s.send(key.tab);
    try s.waitForText("x = val(x)  i32");
    try s.send(key.shift_f5);
    try s.waitForTextGone("Variables"); // the session ended: the dock it opened is closed
}

test "program input in the terminal: i on the debug pane's Output tab sends a typed line to the program" {
    var d = try Dir.init(&.{.{ "a.zig", "one\ntwo\nthree\nfour\nfive\n" }});
    defer d.deinit();
    try d.tmp.dir.createDir(std.testing.io, ".lcod", .default_dir);
    try d.write(".lcod/launch.zon", ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\", .input = true } } }");
    const cwd = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const fake = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ cwd, std.mem.span(fake_dap_path) });
    defer std.testing.allocator.free(fake);
    const fake_z = try std.testing.allocator.dupeSentinel(u8, fake, 0);
    defer std.testing.allocator.free(fake_z);
    _ = setenv("LCOD_DAP", fake_z, 1);
    defer _ = unsetenv("LCOD_DAP");

    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.down ++ key.down);
    try s.send(key.f9);
    try s.send(key.f5);
    try s.waitForText("main  a.zig:3");
    try s.send(key.alt_down);
    try s.send(key.tab ++ key.tab ++ key.tab ++ key.tab ++ key.tab); // to Output
    try s.waitForText("no output (i types a line)");
    try s.send("i");
    try s.waitForText("Program input");
    try s.send("typed-into-it\r");
    try s.waitForTextGone("Program input");
    try s.waitForText("typed-into-it");
    try s.send(key.shift_f5);
    try s.waitForTextGone("Variables");
}

test "a breakpoint on a line without code is a hollow circle in the gutter while debugging, and a program that ends without stopping says why" {
    var d = try Dir.init(&.{.{ "a.zig", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n" }});
    defer d.deinit();
    try d.tmp.dir.createDir(std.testing.io, ".lcod", .default_dir);
    try d.write(".lcod/launch.zon", ".{ .configurations = .{ .{ .name = \"run\", .program = \"${workspaceFolder}/prog\" } } }");
    const cwd = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const fake = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ cwd, std.mem.span(fake_dap_path) });
    defer std.testing.allocator.free(fake);
    const fake_z = try std.testing.allocator.dupeSentinel(u8, fake, 0);
    defer std.testing.allocator.free(fake_z);
    _ = setenv("LCOD_DAP", fake_z, 1);
    defer _ = unsetenv("LCOD_DAP");

    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.down ++ key.down); // line 3
    try s.send(key.f9);
    try s.send(key.down ++ key.down ++ key.down ++ key.down ++ key.down); // line 8
    try s.send(key.f9);
    try s.send(key.f5);
    try s.waitForText("stopped at breakpoint in main (a.zig:3)");
    try waitForRow(&s, 7, "\u{25cb}"); // the hollow circle on line 8: the adapter could not place it
    const placed = try s.rowText(2);
    defer s.gpa.free(placed);
    try std.testing.expect(!std.mem.startsWith(u8, placed, "\u{25cb}"));
    try s.send(key.f5); // line 8 is never hit: the program ends
    try s.waitForText("exited with code 0");
    try std.testing.expect(!try s.screenHas("\u{25cb}"));
}

test "a breakpoint shows in the gutter when the file has more than 999 lines" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (0..1500) |i| try text.print(std.testing.allocator, "const line_{d} = @import(\"std\"); // fn pub\n", .{i + 1});
    var d = try Dir.init(&.{.{ "big.zig", text.items }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"big.zig"});
    defer s.deinit();
    try s.send(key.down ++ key.down); // line 3
    try s.send(key.f9);
    const row = try s.rowText(2);
    defer s.gpa.free(row);
    try std.testing.expect(std.mem.startsWith(u8, row, "\u{25cf}"));
    try expectRow(&s, 2, "   3 ");
    // and far down the file, where the line numbers have four digits
    try s.send(key.ctrl_end);
    try s.send(key.up ++ key.up);
    try s.send(key.f9);
    try s.waitForText("1499");
    var found = false;
    var r: usize = 0;
    while (r < 22) : (r += 1) {
        const t = try s.rowText(r);
        defer s.gpa.free(t);
        if (std.mem.indexOf(u8, t, "1499 const") != null) {
            found = std.mem.startsWith(u8, t, "\u{25cf}1499"); // the mark in the first column, the number in the next four
        }
    }
    if (!found) s.dump();
    try std.testing.expect(found);
}

test "the breakpoint list in the bottom dock, with no session: c sets a condition (the mark becomes a diamond), l a log message" {
    var d = try Dir.init(&.{.{ "a.zig", "one\ntwo\nthree\nfour\nfive\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.down ++ key.down); // line 3
    try s.send(key.f9);
    try s.send(key.alt_3); // the bottom dock, with the focus
    try s.waitForText("Breakpoints");
    try s.send(key.tab ++ key.tab ++ key.tab); // Stack, Variables, Watch, Breakpoints
    try s.waitForText("a.zig:3");
    try s.send("c");
    try s.waitForText("Breakpoint condition");
    try s.send("x > 3\r");
    try s.waitForText("if x > 3");
    try expectRow(&s, 2, "\u{25c6}"); // the gutter's diamond
    try s.send("l");
    try s.waitForText("Log message");
    try s.send("hit\r");
    try s.waitForText("log hit");
    try expectRow(&s, 2, "\u{25c7}");
    try s.send(key.delete); // the breakpoint is gone
    try s.waitForText("no breakpoints");
}

test "marks: Alt+K m t puts a blue mark in the gutter, m e writes its note, m l lists it and Enter goes there, m t again removes it" {
    var d = try Dir.init(&.{.{ "a.zig", "one\ntwo\nthree\nfour\nfive\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.down ++ key.down); // line 3
    try s.send(key.leader ++ "mt");
    try expectRow(&s, 2, "\u{25aa}");
    try s.send(key.leader ++ "me");
    try s.waitForText("Mark note");
    try s.send("look here\r");
    try s.send(key.up ++ key.up); // line 1
    try s.send(key.leader ++ "ml");
    try s.waitForText("a.zig:3  look here  | three");
    try s.send("\r");
    try s.waitForTextGone("look here  |");
    try s.send(key.leader ++ "mt"); // off again
    const row = try s.rowText(2);
    defer s.gpa.free(row);
    try std.testing.expect(!std.mem.startsWith(u8, row, "\u{25aa}"));
}

test "sessions: with no file named the last session comes back and is kept at quit; with files named it is left alone" {
    var d = try Dir.init(&.{ .{ "a.zig", "const a = 1;\nconst a2 = 2;\n" }, .{ "b.zig", "const bee = 1;\n" } });
    defer d.deinit();
    try d.tmp.dir.createDir(std.testing.io, ".lcod", .default_dir);
    try d.write(".lcod/session.zon", ".{ .current = \"b.zig\", .files = .{ .{ .path = \"a.zig\", .line = 1, .col = 0 }, .{ .path = \"b.zig\", .line = 0, .col = 6 } } }");
    {
        // no file named: the session's files are open, b.zig is the current one with the caret where it was
        var s = try Session.startFull(std.testing.allocator, 24, 80, d.path, &.{}, "const bee", null, false, null, false, false);
        defer s.deinit();
        try s.waitForText("const bee = 1;");
        try s.waitForText("1:7");
        try s.send(key.leader ++ "bn"); // the next buffer: a.zig, with its caret on line 2
        try s.waitForText("const a2 = 2;");
        try s.waitForText("2:1");
        try s.send(key.leader ++ "q");
        try std.testing.expectEqual(@as(u8, 0), try s.waitExit());
    }
    const kept = try d.read(".lcod/session.zon");
    defer std.testing.allocator.free(kept);
    try std.testing.expect(std.mem.indexOf(u8, kept, "a.zig") != null and std.mem.indexOf(u8, kept, "b.zig") != null);
    try d.write(".lcod/session.zon", ".{ .current = \"b.zig\", .files = .{ .{ .path = \"b.zig\", .line = 0, .col = 0 } } }");
    {
        // a file named: that file only, and the session file is not touched
        var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
        defer s.deinit();
        try s.waitForText("const a = 1;");
        try s.send(key.leader ++ "q");
        try std.testing.expectEqual(@as(u8, 0), try s.waitExit());
    }
    const same = try d.read(".lcod/session.zon");
    defer std.testing.allocator.free(same);
    try std.testing.expect(std.mem.indexOf(u8, same, "a.zig") == null);
}

test "recovery: unsaved text comes back after the editor was killed, with a note" {
    var d = try Dir.init(&.{.{ "note.txt", "first line\n" }});
    defer d.deinit();
    const settings = try std.fs.path.joinZ(std.testing.allocator, &.{ d.path, "config", "settings.zon" });
    defer std.testing.allocator.free(settings);

    var s = try Session.startRecovery(std.testing.allocator, 24, 80, d.path, &.{"note.txt"}, settings.ptr);
    try s.waitForText("note.txt");
    try s.send("typed ");
    const want = "typed first line\n";
    const deadline = Session.nowMs() + 8000;
    while (!(try recoveryHas(&d, want))) {
        if (Session.nowMs() >= deadline) {
            s.dump();
            s.deinit();
            return error.CopyNeverWritten;
        }
        _ = try s.pump(50);
    }
    // A kill, not a quit: the copies must stay, exactly as a crash would leave them.
    _ = std.c.kill(s.pid, .KILL);
    var status: c_int = 0;
    _ = std.c.waitpid(s.pid, &status, 0);
    s.exited = 137; // reaped already: `deinit` must not kill a pid that may be reused
    s.deinit();

    var again = try Session.startRecovery(std.testing.allocator, 24, 80, d.path, &.{"note.txt"}, settings.ptr);
    defer again.deinit();
    try again.waitForText("typed first line");
    try again.waitForText("recovered");
}

test "Shift+F5 stops debugging, and F5 with no launch file opens the launch picker, which offers the language's default and Esc closes" {
    var d = try Dir.init(&.{.{ "a.zig", "one\ntwo\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.f5);
    try s.waitForText("Run the built-in default for Zig");
    try std.testing.expect(try s.screenHas("Create .lcod/launch.zon for Zig"));
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Run the built-in default for Zig"));
    try s.send(key.shift_f5);
    try s.waitForText("not debugging");
}

test "Alt+K d s lists the launch configurations, Enter starts the chosen one, and Esc closes the picker" {
    var d = try Dir.init(&.{.{ "a.zig", "one\ntwo\n" }});
    defer d.deinit();
    try d.tmp.dir.createDir(std.testing.io, ".lcod", .default_dir);
    try d.write(".lcod/launch.zon",
        \\.{ .configurations = .{
        \\    .{ .name = "one", .program = "${workspaceFolder}/one" },
        \\    .{ .name = "second", .program = "${workspaceFolder}/two" },
        \\} }
    );
    const cwd = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const fake = try std.fs.path.resolveAlloc(std.testing.allocator, &.{ cwd, std.mem.span(fake_dap_path) });
    defer std.testing.allocator.free(fake);
    const fake_z = try std.testing.allocator.dupeSentinel(u8, fake, 0);
    defer std.testing.allocator.free(fake_z);
    _ = setenv("LCOD_DAP", fake_z, 1); // the editor starts the fake adapter as `lldb-dap`
    defer _ = unsetenv("LCOD_DAP");

    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
    defer s.deinit();
    try s.send(key.leader ++ "ds");
    try s.waitForText("Up/Down, Enter, Esc");
    try s.waitForText("Launch");
    try s.waitForText("one  any  ${workspaceFolder}/one");
    try s.waitForText("second  any  ${workspaceFolder}/two");

    try s.send(key.escape); // closes the picker, starting nothing
    try std.testing.expect(!try s.screenHas("Up/Down, Enter, Esc"));

    try s.send(key.leader ++ "ds");
    try s.waitForText("Up/Down, Enter, Esc");
    try s.send(key.down);
    try s.send("\r"); // the second configuration
    try s.waitForText("exited with code 0"); // the fake has no breakpoints: it ran to the end

    // The one run last is the second: the picker says so on its row.
    try s.send(key.leader ++ "ds");
    try s.waitForText("last used");
    var on_second = false;
    for (0..24) |row| {
        const text = try s.rowText(row);
        defer s.gpa.free(text);
        if (std.mem.indexOf(u8, text, "last used") == null) continue;
        if (std.mem.indexOf(u8, text, "second") != null) on_second = true;
        try std.testing.expect(std.mem.indexOf(u8, text, "one  any") == null);
    }
    try std.testing.expect(on_second);
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Up/Down, Enter, Esc"));
}

test "F12 goes to the definition under the caret, and Ctrl+Alt+Left goes back to where it came from" {
    var d = try Dir.init(&.{ .{ "a.zig", "x\njump here\n" }, .{ "b.zig", "l0\nl1\n    target\n" } });
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();
    try s.send(key.down ++ key.right ++ key.right); // on `jump`
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("target")) { // the server needs a moment to start
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.NoJump;
        }
        try s.send(key.f12);
        _ = try s.pump(300);
    }
    try s.waitForText("3:5"); // line 2, column 4 of b.zig, 1-based
    try s.waitForText("b.zig");

    try s.send(key.ctrl_alt_left);
    try s.waitForText("jump here");
    try s.waitForText("2:3"); // exactly where it was
    try s.send(key.ctrl_alt_left); // nothing left to go back to
    try s.waitForText("nowhere to go back to");
}

test "Alt+K l r lists the places the name is used, Enter opens one, and Esc closes the list" {
    var d = try Dir.init(&.{.{ "a.zig", "foo\nfoo bar\n" }});
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();

    // the server needs a moment to start: ask for a definition until it answers (nothing is defined, which it says)
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("no definition found")) {
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.ServerNotUp;
        }
        try s.send(key.f12);
        _ = try s.pump(300);
    }

    try s.send(key.leader ++ "lr");
    try s.waitForText("References"); // the list's title
    try s.waitForText("a.zig:1"); // `foo` on the first line (1-based) and on the second
    try s.waitForText("a.zig:2");

    // Down and Enter open the second place, and the list stays until Esc
    try s.send(key.down);
    try s.send(key_enter);
    _ = try s.pump(300); // the opened place shows in the pane's bar, which the list covers: give it a moment
    try std.testing.expect(try s.screenHas("a.zig:1")); // the list is still there
    try s.send(key.escape);
    try s.waitForText("2:1"); // the bar is back, with the caret on the second place
    try std.testing.expect(!try s.screenHas("a.zig:1"));

    // and Esc closes a list without opening anything
    try s.send(key.home);
    try s.send(key.leader ++ "lr");
    try s.waitForText("a.zig:2");
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("a.zig:2"));
}

test "Alt+K l h shows the hover text in a box beside the caret, Ctrl+Down scrolls it, and Esc dismisses it" {
    var d = try Dir.init(&.{.{ "a.zig", "const x = verbose;\nconst y = verbose;\n" }});
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();

    // one caret with `verbose` selected (cells 10 to 17): Esc must dismiss the box and leave the selection alone
    try s.send(key.home);
    for (0..10) |_| try s.send(key.right);
    for (0..7) |_| try s.send(key.shift_right);
    try s.waitForText("1:18");

    // the server needs a moment to start: ask until the box is there
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("hover line 01")) {
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.NoHoverBox;
        }
        try s.send(key.leader ++ "lh");
        _ = try s.pump(300);
    }
    // the whole text is in the box, not just the first line, and the rest is below the twelve lines shown
    try std.testing.expect(try s.screenHas("fn verbose() void"));
    try std.testing.expect(try s.screenHas("hover line 11"));
    try std.testing.expect(!try s.screenHas("hover line 14"));

    try s.send(key.ctrl_down); // one line down: the next one comes into view
    try s.waitForText("hover line 12");
    try std.testing.expect(!try s.screenHas("fn verbose() void"));

    try s.send(key.escape); // the box goes, the selection stays (a collapsed caret would have nothing to copy)
    try std.testing.expect(!try s.screenHas("hover line"));
    try std.testing.expect(!try s.screenHas("fn verbose()"));
    try s.send("\x03"); // Ctrl+C copies the selection: Esc did not collapse it
    try s.waitForText("copied 7 characters");
}

test "completion as you type: off at first, switched on with Alt+K l a, and then a word of two letters opens the list" {
    var d = try Dir.init(&.{.{ "a.zig", "\n" }});
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("no definition found")) { // asking where nothing is defined: said when the server is up
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.ServerNotUp;
        }
        try s.send(key.f12);
        _ = try s.pump(300);
    }
    try s.send("al"); // off: nobody asks
    _ = try s.pump(600);
    try std.testing.expect(!try s.screenHas("alphabet"));
    try s.send(key.backspace ++ key.backspace);

    try s.send(key.leader ++ "la");
    try s.waitForText("completion as you type: on");
    try s.send("al");
    try s.waitForText("alphabet"); // the list opened by itself
    try s.send(key.escape);
    try s.send(key.leader ++ "la");
    try s.waitForText("completion as you type: off");
}

test "Ctrl+Left and Ctrl+Right go by words, Ctrl+Home and Ctrl+End to the ends, Ctrl+H deletes a word back" {
    var d = try Dir.init(&.{.{ "a.txt", "foo bar_baz  (x)\nnext\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.send(key.ctrl_right);
    try s.waitForText("1:4");
    try s.send(key.ctrl_right);
    try s.waitForText("1:12");
    try s.send(key.ctrl_left);
    try s.waitForText("1:5");
    try s.send(key.ctrl_end);
    try s.waitForText("3:1");
    try s.send(key.ctrl_home);
    try s.waitForText("1:1");
    try s.send(key.ctrl_right); // after `foo`
    try s.send(key.alt_backspace); // a word back
    try s.waitForText(" bar_baz  (x)");
    try std.testing.expect(!try s.screenHas("foo"));
    try s.send(key.ctrl_right); // after `bar_baz`
    try s.send(key.ctrl_delete); // a word forward: the blanks, then `(`
    try s.waitForText(" bar_bazx)"); // the two blanks and the bracket went
}

test "Alt+Shift+Down and Up move the line, Shift+Tab takes the indentation off, Ctrl+/ toggles the comment" {
    var d = try Dir.init(&.{ .{ "a.zig", "a\nb\nc\n" }, .{ "i.txt", "        x\n" } });
    defer d.deinit();
    {
        var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
        defer s.deinit();
        try s.send(key.alt_shift_down);
        try s.waitForText("2:1");
        try expectRow(&s, 0, "b");
        try expectRow(&s, 1, "a");
        try s.send(key.alt_shift_up);
        try expectRow(&s, 0, "a");
        try s.send(key.ctrl_slash);
        try s.waitForText("// a");
        try s.send(key.ctrl_slash);
        try std.testing.expect(!try s.screenHas("// a"));
    }
    {
        var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"i.txt"});
        defer s.deinit();
        try s.send(key.shift_tab);
        try s.waitForText("    x");
        try std.testing.expect(!try s.screenHas("        x"));
    }
}

test "Ctrl+/ and the leader's comment chord toggle every line a selection touches, blank ones left alone" {
    var d = try Dir.init(&.{ .{ "a.zig", "a\n  b\n\nc\nd\n" }, .{ "a.py", "x\ny\n" } });
    defer d.deinit();
    {
        var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.zig"});
        defer s.deinit();
        try s.send(key.shift_down);
        try s.send(key.shift_down);
        try s.send(key.shift_down);
        try s.send(key.shift_down);
        try s.send(key.ctrl_slash);
        try s.waitForText("// c"); // the selection reaches the start of "d": c is taken, d is not
        try expectRow(&s, 0, "// a");
        try expectRow(&s, 1, "//   b");
        try std.testing.expect(!try s.screenHas("// d")); // the line the selection only reaches the start of is left out
        try s.send(key.ctrl_slash);
        try s.waitForText("1 a");
        try std.testing.expect(!try s.screenHas("//"));
    }
    {
        // the leader's chord, for a terminal that does not send Ctrl+/ (Alt+K t m), on a file with another comment
        var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.py"});
        defer s.deinit();
        try s.send(key.shift_down);
        try s.send(key.shift_down); // to the start of the empty last line: x and y are both taken
        try s.send(key.leader);
        try s.send("tm");
        try s.waitForText("# x");
        try expectRow(&s, 1, "# y");
    }
}

test "Ctrl+P lists the project's files, typing narrows them, Enter opens one" {
    var d = try Dir.init(&.{ .{ "build.zig", "b\n" }, .{ "docs/a.md", "a\n" }, .{ "src/main.zig", "main\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{});
    defer s.deinit();
    try s.send(key.ctrl_p);
    try s.waitForText("Open");
    try s.waitForText("src/main.zig");
    try s.waitForText("build.zig");
    try s.send("smn");
    try std.testing.expect(!try s.screenHas("build.zig"));
    try s.send("\r");
    // the file's text in the first row: nothing on the screen before the list closed says this ("main.zig" was in the list)
    try s.waitForText("1 main");
    try std.testing.expect(!try s.screenHas("Open  "));
}

test "Alt+K f p lists what fits under the prompt as the path is typed, and Tab completes it" {
    var d = try Dir.init(&.{ .{ "alpha.txt", "ALPHA\n" }, .{ "beta.txt", "BETA\n" }, .{ "sub/inner.txt", "INNER\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"beta.txt"});
    defer s.deinit();
    try s.send(key.leader ++ "fp");
    try s.waitForText("Open path");
    try s.waitForText("alpha.txt"); // the root's entries are listed before anything is typed
    try std.testing.expect(try s.screenHas("sub/"));
    try s.send("su");
    try waitForRowsWith(&s, "alpha.txt", 0); // narrowed: only `sub/` fits
    try std.testing.expect(try s.screenHas("sub/"));
    try s.send(key_tab);
    try s.waitForText("Open path: sub/"); // completed, with its slash
    try s.send("in");
    try s.send(key_tab);
    try s.waitForText("sub/inner.txt");
    try s.send(key_enter);
    try s.waitForText("1 INNER");
}

test "a path that is not there lists nothing and says nothing while it is typed" {
    var d = try Dir.init(&.{.{ "a.txt", "A\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.send(key.leader ++ "fp");
    try s.waitForText("Open path");
    try s.send("no/such/dir/x");
    try s.waitForText("Open path: no/such/dir/x");
    try std.testing.expect(!try s.screenHas("Tab completes")); // nothing fits: no list at all
    try std.testing.expect(!try s.screenHas("nothing matches"));
    try std.testing.expect(!try s.screenHas("cannot"));
    try std.testing.expect(!try s.screenHas("not found"));
    try s.send(key.escape);
}

test "Alt+P opens the command palette, like F1; Esc closes it" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send("\x1bp"); // Alt+P
    try s.waitForText("Up/Down, Enter, Esc");
    try s.send("quit");
    try s.waitForText("Quit");
    try s.send(key.escape);
    try std.testing.expect(!try s.screenHas("Up/Down, Enter, Esc"));
    try s.send("\x1bp"); // and it opens again
    try s.waitForText("Up/Down, Enter, Esc");
    try s.send(key.escape);
}

test "F1 opens the command palette with what applies and each action's chord; Enter runs the chosen one" {
    var d = try Dir.init(&.{.{ "a.txt", "hello\nworld\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.send(key.f1);
    try s.waitForText("Run"); // the header: the list is longer than the screen, so it is narrowed by typing
    try s.waitForText("Up/Down, Enter, Esc"); // and says how to use it
    try s.send("select all");
    try s.waitForText("Select all");
    try s.waitForText("Alt+K e a"); // the chord, in the detail
    try s.send("\x15"); // Ctrl+U clears what was typed
    try s.send("go to line");
    try s.send("\r");
    try s.waitForText("Go to line"); // the prompt the action opens
    try s.send("2:3\r");
    try s.waitForText("2:3");
}

test "Ctrl+G asks for a line and goes there, and refuses what is not one" {
    var d = try Dir.init(&.{.{ "a.txt", "abc\ndefgh\n" }});
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.send(key.ctrl_g);
    try s.waitForText("Go to line");
    try s.send("2:4\r");
    try s.waitForText("2:4");
    try s.send(key.ctrl_g);
    try s.send("zz\r");
    try s.waitForText("not a line");
}

/// A repository on `main` with `a.txt` committed (three short lines); skips the test when git cannot run.
fn gitRepo(d: *Dir) !void {
    try git(d.path, &.{ "init", "-q" });
    try git(d.path, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
    try git(d.path, &.{ "add", "." });
    try git(d.path, &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first" });
}

test "version control: the branch is in the status, a changed line a bar in the gutter, a deleted one a wedge there" {
    var d = try Dir.init(&.{.{ "a.txt", "one\ntwo\nthree\n" }});
    defer d.deinit();
    try gitRepo(&d);
    var s = try Session.startInVcs(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try waitForRow(&s, status_row, "a.txt"); // the pane's bar says the file
    try waitForRow(&s, global_row, "main"); // the window's bar says the branch
    try expectRow(&s, 0, "1 one");

    // the gutter is five columns wide for three lines (the numbers in the first four): the mark is in the last, column 4 (0-based)
    const mark_col = 4;
    try s.send(key.down);
    try s.send("X"); // "Xtwo": line 2 is modified
    try s.waitForText("Xtwo");
    try s.waitForText("▎");
    {
        var sc = try s.screen();
        defer sc.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u21, 0x258E), sc.cells[1 * sc.cols + mark_col]);
    }

    // delete line 2: the removal is marked on the line that follows it
    try s.send(key.leader ++ "elk");
    try s.waitForText("▔");
    {
        var sc = try s.screen();
        defer sc.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u21, 0x2594), sc.cells[1 * sc.cols + mark_col]);
    }
    try expectRow(&s, 1, "three");
    try waitForRow(&s, status_row, "a.txt");
    try waitForRow(&s, global_row, "main");
}

test "the diff pane: Alt+K h d shows the changed hunk in the right dock, r reverts it, and the pane says there is nothing left" {
    var d = try Dir.init(&.{.{ "a.txt", "one\ntwo\nthree\n" }});
    defer d.deinit();
    try gitRepo(&d);
    var s = try Session.startInVcs(std.testing.allocator, 24, 100, d.path, &.{"a.txt"});
    defer s.deinit();
    try waitForRow(&s, global_row, "main");
    try s.send(key.down);
    try s.send("X"); // "Xtwo"
    try s.waitForText("Xtwo");
    try s.send(key.leader ++ "hd");
    try s.waitForText("@@ -1,3 +1,3 @@");
    try s.waitForText("- two");
    try s.waitForText("+ Xtwo");
    // r: the hunk goes back to the committed text; the pane then says so
    try s.send("r");
    try s.waitForText("no changes");
    try s.waitForTextGone("Xtwo");
}

test "with version control off there is no branch in the status and no change bar in the gutter" {
    var d = try Dir.init(&.{.{ "a.txt", "one\ntwo\nthree\n" }});
    defer d.deinit();
    try gitRepo(&d);
    // startIn leaves LCOD_NO_VCS set: the repository is there, the editor does not read it
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
    defer s.deinit();
    try s.waitForText("a.txt");
    try std.testing.expect(!try s.screenHas("(main)"));
    try s.send(key.down);
    try s.send("X");
    try s.waitForText("a.txt*");
    try std.testing.expect(!try s.screenHas("(main)"));
    try std.testing.expect(!try s.screenHas("▎"));
}

test "Alt+K l n asks for the new name, starting with the old one, and renames everywhere in the file" {
    var d = try Dir.init(&.{.{ "a.zig", "foo foo\nbar\n" }});
    defer d.deinit();
    const fake = try fakeServerPath(std.testing.allocator);
    defer std.testing.allocator.free(fake);
    var s = try Session.startExpecting(std.testing.allocator, 24, 80, d.path, &.{"a.zig"}, "1:1", fake);
    defer s.deinit();

    // wait for the server (see the references test)
    const deadline = Session.nowMs() + 8000;
    while (!try s.screenHas("no definition found")) {
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.ServerNotUp;
        }
        try s.send(key.f12);
        _ = try s.pump(300);
    }
    try s.send(key.home); // on `foo`
    try s.send(key.leader ++ "ln");
    try s.waitForText("Rename to"); // the prompt, with the old name in it
    try s.waitForText("Rename to foo");
    try s.send("\x15"); // Ctrl+U clears the line
    try s.send("quux");
    try s.send(key_enter);
    try s.waitForText("quux quux"); // both on the first line
    try s.waitForText("renamed 2 places");
}

// ---- panes (split views) ----

fn occurrences(hay: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, hay, needle);
}

fn rowCount(s: *Session, n: usize, needle: []const u8) !usize {
    const text = try s.rowText(n);
    defer s.gpa.free(text);
    return occurrences(text, needle);
}

/// Waits until row `n` holds `needle` exactly `times` times.
fn waitForRowCount(s: *Session, n: usize, needle: []const u8, times: usize) !void {
    const deadline = Session.nowMs() + 8000;
    while (Session.nowMs() < deadline) {
        if (try rowCount(s, n, needle) == times) return;
        if (!try s.pump(50)) break;
    }
    s.dump();
    std.debug.print("row {d} should hold {s} {d} times\n", .{ n + 1, needle, times });
    return error.RowCountNeverReached;
}

fn paneSession(d: *Dir) !Session {
    return Session.startIn(std.testing.allocator, 24, 80, d.path, &.{"a.txt"});
}

const pane_text = "alpha\nbeta\ngamma\n";

test "Alt+W then an arrow splits the screen: two panes with a seam, the same text in both" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 1), try rowCount(&s, 0, "alpha"));
    try s.send(key.alt_w);
    try s.waitForText("Shift+Arrows"); // the mode lists its keys, like Alt+K
    try s.send(key.right);
    try s.waitForText("\u{2502}"); // the seam
    try waitForRowCount(&s, 0, "alpha", 2);
    try waitForRowCount(&s, 1, "beta", 2);
    try std.testing.expect(!try s.screenHas("Shift+Arrows")); // the mode is over
}

/// The column of `needle` on row `n` (0 based) of the screen, or null.
fn columnOn(s: *Session, n: usize, needle: []const u8) !?usize {
    const row = try s.rowText(n);
    defer std.testing.allocator.free(row);
    return std.mem.indexOf(u8, row, needle);
}

test "Alt+W m shows where the pane would go with a box saying Move here, and Enter moves it" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.down); // the right pane's caret, so that the two bars differ
    try s.waitForText("2:1");
    try std.testing.expect((try columnOn(&s, 22, "2:1")).? > 40);

    try s.send(key.alt_w);
    try s.waitForText("Shift+Arrows");
    try s.send("m");
    try s.waitForText("Choose a place");
    try s.send(key.left);
    try s.waitForText("Move here");
    try s.send(key.escape);
    _ = try s.pump(200);
    try std.testing.expect(!try s.screenHas("Move here"));
    try std.testing.expect((try columnOn(&s, 22, "2:1")).? > 40); // Esc: nothing moved

    try s.send(key.alt_w);
    try s.waitForText("Shift+Arrows");
    try s.send("m");
    try s.waitForText("Choose a place");
    try s.send(key.left);
    try s.waitForText("Move here");
    try s.send(key.left); // the middle of the left pane: trade
    _ = try s.pump(200);
    try s.send("\r");
    _ = try s.pump(300);
    try std.testing.expect(!try s.screenHas("Move here"));
    try std.testing.expect(!try s.screenHas("Choose a place"));
    try std.testing.expect((try columnOn(&s, 22, "2:1")).? < 40);
    try waitForRowCount(&s, 0, "alpha", 2); // Enter was the mode's, not a new line
}

test "typing goes to the focused pane's caret and shows in both panes: they are one document" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send("X");
    try waitForRowCount(&s, 0, "Xalpha", 2);
    try s.send(key.ctrl_z);
    try waitForRowCount(&s, 0, "alpha", 2);
    try std.testing.expectEqual(@as(usize, 0), try rowCount(&s, 0, "Xalpha"));
}

test "the key that ends the Alt+W mode is not typed into the text" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ "x" ++ "y"); // x ends the mode and does nothing; y is typed
    try s.waitForText("yalpha");
    try std.testing.expect(!try s.screenHas("xyalpha"));
    try std.testing.expect(!try s.screenHas("xalpha"));
    // Esc cancels. It is its own write: an Esc and a letter together are one key, Alt+letter, to a terminal.
    try s.send(key.alt_w);
    try s.waitForText("Shift+Arrows");
    try s.send(key.escape);
    _ = try s.pump(200);
    try std.testing.expect(!try s.screenHas("Shift+Arrows"));
    try s.send("z");
    try s.waitForText("yzalpha"); // typed at the caret, after the y
    // an Alt+letter in the mode is the mode's key: swallowed, nothing is typed
    try s.send(key.alt_w ++ "\x1bx");
    _ = try s.pump(200);
    try s.send("q");
    try s.waitForText("yzqalpha");
    try std.testing.expectEqual(@as(usize, 0), try rowCount(&s, 0, "x")); // the text row has no x (the status bar has one in a.txt)
}

test "Alt+arrows move the focus to the neighbouring pane, and each pane keeps its own caret" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.down); // the new (right) pane goes to line 2
    try s.waitForText("2:1");
    try s.send(key.alt_left);
    try s.waitForText("1:1"); // the left pane never moved
    try s.send(key.alt_right);
    try s.waitForText("2:1");
    try s.send(key.alt_right); // the edge: nothing happens
    try s.send("q");
    try s.waitForText("2:2");
}

test "a click in the other pane gives it the focus and puts its caret there" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.down);
    try s.waitForText("2:1");
    try s.send(key.click(6, 3)); // the left pane, third text row: "gamma"
    try waitForRow(&s, status_row, "3:"); // the left pane's bar says where its caret is
    try s.send(key.click(60, 1)); // the right pane, first row
    try waitForRow(&s, status_row, "1:");
}

test "Alt+W then w closes the focused pane" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.down);
    try waitForRowsWith(&s, " lines", 2); // the upper pane's bar, the seam between the panes one above the other, and the lower pane's
    try s.send(key.alt_w ++ "w");
    try waitForRowsWith(&s, " lines", 1);
    try std.testing.expectEqual(@as(usize, 1), try rowCount(&s, 0, "alpha"));
    try s.send(key.alt_w ++ "w"); // the only pane: nothing to close
    try s.waitForText("only pane");
}

test "the leader's w menu splits and closes too: Alt+K w l, Alt+K w c" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.leader ++ "wl");
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.leader ++ "wfh"); // focus left
    try s.send(key.leader ++ "wc"); // close the focused (left) one
    try waitForRowCount(&s, 0, "alpha", 1);
    try std.testing.expect(!try s.screenHas("\u{2502}"));
}

test "a pane can show another buffer: the first keeps its file" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.leader ++ "bc"); // a new buffer, in the focused pane
    try waitForRowCount(&s, 0, "alpha", 1);
    try s.waitForText("\u{2502}");
    try s.send("hello");
    try s.waitForText("hello");
    try s.send(key.alt_left);
    try s.send(key.end);
    try s.waitForText("1:6"); // alpha
}

test "the wheel scrolls the pane under the pointer, and the other pane keeps its place" {
    const text = try numberedLines(std.testing.allocator, 80);
    defer std.testing.allocator.free(text);
    var d = try Dir.init(&.{.{ "a.txt", text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "L1", 2);
    try s.send(comptime key.wheel_down(10, 5) ++ key.wheel_down(10, 5)); // over the left pane: six lines
    try waitForRow(&s, 0, "L7");
    try std.testing.expectEqual(@as(usize, 1), try rowCount(&s, 0, "L1")); // the right pane still starts at L1
}

test "Alt+Up and Alt+Down no longer add carets, and Ctrl+Alt+Up and Ctrl+Alt+Down do" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_down ++ key.alt_up); // one pane: the focus has nowhere to go, and no caret appears
    try s.send("x");
    try s.waitForText("1:2");
    try std.testing.expect(!try s.screenHas("carets"));
    try s.send(key.ctrl_alt_down);
    try s.waitForText("2 carets");
    try s.send(key.ctrl_alt_up); // above the newest caret: line 1 already has one
    try s.send(key.escape);
}

test "the panes follow a resize" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.resize(12, 50);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.waitForText("\u{2502}");
}

test "Alt+2 shows the right dock (the agent pane); typing reaches no buffer; Alt+Left gives the focus back; Alt+2 hides it" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.waitForText("1 alpha");

    try s.send(key.alt_2);
    try s.waitForText("no agent: set LCOD_ACP"); // the right dock holds the agent pane first, then the diff; with no agent configured its status row says so
    try s.waitForText("Agent Diff"); // the dock's tabs
    try expectRow(&s, 0, "alpha"); // the pane is beside it, still showing the text

    // The dock has the focus: typed text goes to the pane's prompt, never to the buffer.
    try s.send("x");
    _ = try s.pump(200);
    try std.testing.expect(!try s.screenHas("xalpha"));
    try std.testing.expect(!try s.screenHas("a.txt*")); // the buffer was not modified
    try expectRow(&s, 0, "alpha");

    // From the right dock the panes lie to its left; the pane that had the focus still has it.
    try s.send(key.alt_left);
    try s.send("y");
    try s.waitForText("yalpha");
    try std.testing.expect(!try s.screenHas("xyalpha"));

    // A click in the dock gives it the focus (typing is swallowed); a click in the pane takes the focus back.
    try s.send(key.click(60, 5));
    try s.send("z");
    _ = try s.pump(200);
    try std.testing.expect(!try s.screenHas("zyalpha"));
    try s.send(key.click(5, 1)); // the pane's text starts at column 5 (1-based; the gutter is left of it)
    try s.send("w");
    try s.waitForText("wyalpha");
    try std.testing.expect(!try s.screenHas("wzyalpha"));

    try s.send(key.alt_2);
    try s.waitForTextGone("no agent: set LCOD_ACP");
    try expectRow(&s, 0, "1 wyalpha"); // the panes have the whole area again
}

test "Alt+W d: the docks mode shows a list, 2 opens the right dock, l lists the panels and f shows the files tree" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.waitForText("1 alpha");
    try s.send(key.alt_w);
    try s.waitForText("Shift+Arrows");
    try s.send("d");
    try s.waitForText("Show or hide"); // the docks mode's list, like Alt+K's
    try s.send("2");
    try s.waitForText("Agent Diff"); // the right dock is open; the mode stays on
    try std.testing.expect(try s.screenHas("Show or hide"));
    try s.send("l");
    try s.waitForText("Debug"); // the list of panels: Files, Agent, Diff, Debug
    try s.waitForText("left dock");
    try s.send("f");
    try s.waitForText(" files"); // the tree is shown, and its dock has the focus
    try s.waitForText("a.txt");
    try std.testing.expect(!try s.screenHas("Show or hide")); // the mode ended with the choice
}

test "Alt+1, Alt+2 and Alt+3 show the left, right and bottom docks; Alt+, and Alt+. change a dock's tab; Alt+Shift+1 sends the focused one to the left" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.waitForText("1 alpha");
    try s.send(key.alt_1);
    try s.waitForText(" files"); // the left dock holds the files tree
    try s.waitForText("a.txt");
    try s.send(key.alt_1);
    try s.waitForTextGone(" files");
    try s.send(key.alt_2);
    try s.waitForText("Agent Diff"); // the right dock has two tabs
    try s.send("\x1b.");
    try s.waitForText("no comparison here"); // Alt+. shows the next tab: the diff (this folder is no git repository)
    try s.send("\x1b,");
    try s.waitForText("no agent: set LCOD_ACP");
    try s.send(key.alt_2);
    try s.waitForTextGone("Agent Diff");
    try s.send(key.alt_3);
    try s.waitForText("Breakpoints");
    // Alt+Shift+1 (a US layout's Alt+!): the bottom dock's contents go to the left dock, which opens (the files tree goes to the bottom); the bottom one is the tree's now
    try s.send(key.alt_shift_1);
    try s.waitForText("Stack Variables"); // the debug pane is on the left now (its tabs are cut by the dock's width)
    try std.testing.expect(!try s.screenHas("Agent Diff")); // and the bottom dock, which the tree went to, is closed as the left one was
}

test "the files tree: Alt+1 shows the project with the current file under the cursor, Enter opens a file, Right opens a folder, and a file made on disk appears by itself" {
    var d = try Dir.init(&.{ .{ "a.txt", "alpha\n" }, .{ "b.txt", "bravo\n" }, .{ "sub/c.txt", "charlie\n" } });
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.waitForText("1 alpha");
    try s.send(key.alt_1);
    try s.waitForText(" files");
    try s.waitForText("b.txt");
    try s.waitForText("sub"); // folders come first, closed
    try std.testing.expect(!try s.screenHas("c.txt"));
    // The cursor is on the file being edited (a.txt): Down goes to b.txt and Enter opens it, the focus going to the panes.
    try s.send("\x1b[B");
    try s.send("\r");
    try s.waitForText("1 bravo");
    try s.send("Q"); // typing reaches the buffer: the focus left the tree
    try s.waitForText("Qbravo");
    // A file made on disk shows in the open tree with no key.
    try d.write("new.txt", "n\n");
    try s.waitForText("new.txt");
    // Back into the tree: Home is the folder, Right opens it.
    try s.send(key.alt_left);
    try s.send("\x1b[H");
    try s.send("\x1b[C");
    try s.waitForText("c.txt");
    try s.send("\x1b[D"); // Left closes it again
    try s.waitForTextGone("c.txt");
    // What git ignores is hidden by default and shown with `i`: this folder has no repository, so nothing changes, but the key must not type into the buffer.
    try s.send("i");
    _ = try s.pump(200);
    try std.testing.expect(!try s.screenHas("iQbravo"));
}

test "the files tree makes, moves and deletes: n asks for a name and opens the file, m moves it, d asks and only y deletes" {
    var d = try Dir.init(&.{.{ "a.txt", "alpha\n" }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.waitForText("1 alpha");
    try s.send(key.alt_1);
    try s.waitForText(" files");
    try s.send("n");
    try s.waitForText("New file");
    try s.send("z.txt\r");
    try s.waitForText("z.txt"); // made, open in the panes, and in the tree
    try d.expectFile("z.txt", "");
    try s.send(key.alt_left); // back into the tree, on z.txt (the current file)
    try s.send("m");
    try s.waitForText("Move or rename to");
    try s.send("\x15"); // Ctrl+U clears the prompt
    try s.send("y.txt\r");
    try s.waitForText("moved z.txt to y.txt");
    try std.testing.expectError(error.FileNotFound, d.read("z.txt"));
    try d.expectFile("y.txt", "");
    try s.send("d");
    try s.waitForText("Delete (type y to confirm)");
    try s.send("n\r"); // anything but y keeps it
    _ = try s.pump(200);
    try d.expectFile("y.txt", "");
    try s.send("d");
    try s.waitForText("Delete (type y to confirm)");
    try s.send("y\r");
    try s.waitForText("y.txt was deleted on disk"); // the open buffer says its file is gone
    try std.testing.expectError(error.FileNotFound, d.read("y.txt"));
}

test "the leader's list and the palette span the whole window, not the focused pane" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try std.testing.expect(try rowCount(&s, 21, "\u{2502}") == 1); // the seam reaches the last text row
    try s.send(key.leader);
    try s.waitForText("files"); // the which-key list
    // it is drawn over the full width, so the seam is gone from the rows it covers
    try std.testing.expectEqual(@as(usize, 0), try rowCount(&s, 21, "\u{2502}"));
    try s.send(key.escape);
    try waitForRowCount(&s, 21, "\u{2502}", 1);
    try s.send(key.f1); // the palette
    try s.waitForText("Up/Down, Enter, Esc"); // the palette is open
    try std.testing.expectEqual(@as(usize, 0), try rowCount(&s, 21, "\u{2502}"));
    // a command run from the list acts on the focused pane's view: the chord closes the focused (right) pane
    try s.send(key.escape);
    try s.send(key.leader ++ "wc");
    try waitForRowCount(&s, 0, "alpha", 1);
}

test "Alt+W then Shift+arrow moves the pane, and selects nothing" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.leader ++ "bc"); // the right pane shows a new buffer
    try waitForRowCount(&s, 0, "alpha", 1);
    try s.send("hello");
    try s.waitForText("hello");
    const before = try s.rowText(0);
    defer s.gpa.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "alpha").? < std.mem.indexOf(u8, before, "hello").?); // alpha on the left
    try s.send(key.alt_w ++ key.shift_left);
    // the right pane's view moved to the left: hello now comes first
    const deadline = Session.nowMs() + 8000;
    while (true) {
        const now = try s.rowText(0);
        defer s.gpa.free(now);
        const h = std.mem.indexOf(u8, now, "hello");
        const a = std.mem.indexOf(u8, now, "alpha");
        if (h != null and a != null and h.? < a.?) break;
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.PaneNotMoved;
        }
        _ = try s.pump(50);
    }
    // nothing was selected: typing goes in at the caret and replaces nothing
    try s.send("!");
    try s.waitForText("hello!");
    try std.testing.expect(!try s.screenHas("selecting"));
}

test "a modifier key pressed on its own (kitty protocol terminals send it) does not end the Alt+W mode or a chord" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    // the leader, then Shift on its own, then the chord's letters
    try s.send(key.leader ++ key.shift_pressed ++ "wl");
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.leader ++ "bc");
    try waitForRowCount(&s, 0, "alpha", 1);
    try s.send("hello");
    try s.waitForText("hello");
    // the mode, then Shift on its own, then Shift+Left: the pane moves, nothing is selected
    try s.send(key.alt_w ++ key.shift_pressed ++ key.shift_left);
    const deadline = Session.nowMs() + 8000;
    while (true) {
        const now = try s.rowText(0);
        defer s.gpa.free(now);
        const h = std.mem.indexOf(u8, now, "hello");
        const a = std.mem.indexOf(u8, now, "alpha");
        if (h != null and a != null and h.? < a.?) break;
        if (Session.nowMs() > deadline) {
            s.dump();
            return error.PaneNotMoved;
        }
        _ = try s.pump(50);
    }
    try s.send("!");
    try s.waitForText("hello!");
    // Alt pressed on its own, then W: the mode begins
    try s.send(key.alt_pressed ++ key.alt_w);
    try s.waitForText("Shift+Arrows");
}

/// The column (in characters) of the seam `│` in a row, or null.
fn seamColumn(s: *Session, row: usize) !?usize {
    const text = try s.rowText(row);
    defer s.gpa.free(text);
    var col: usize = 0;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |cp| : (col += 1) {
        if (cp == 0x2502) return col;
    }
    return null;
}

fn waitForSeam(s: *Session, row: usize, pred: *const fn (usize) bool) !usize {
    const deadline = Session.nowMs() + 8000;
    while (Session.nowMs() < deadline) {
        if (try seamColumn(s, row)) |c| if (pred(c)) return c;
        if (!try s.pump(50)) break;
    }
    s.dump();
    return error.SeamNeverThere;
}

fn seamRight(c: usize) bool {
    return c > 45;
}
fn seamLeft(c: usize) bool {
    return c < 36;
}
fn seamNear(c: usize) bool {
    return c >= 59 and c <= 61;
}

test "Alt+W s: the arrows move the seam, Esc ends the mode and the arrows move the caret again" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    const start = (try seamColumn(&s, 0)).?;
    try std.testing.expect(start >= 38 and start <= 41); // about the middle of 80 columns
    try s.send(key.alt_w ++ "s");
    try s.waitForText("Move the edges");
    try s.send(key.right ++ key.right ++ key.right); // the focused (right) pane shrinks: the seam goes right
    _ = try waitForSeam(&s, 0, seamRight);
    try std.testing.expect(try s.screenHas("Move the edges")); // the list stays while the mode is on: it is the only sign of it
    try s.send("q"); // swallowed: nothing is typed, the mode stays
    try s.send(key.left ++ key.left ++ key.left ++ key.left ++ key.left ++ key.left ++ key.left ++ key.left);
    _ = try waitForSeam(&s, 0, seamLeft);
    try s.send(key.escape);
    _ = try s.pump(200);
    try std.testing.expect(!try s.screenHas("Move the edges"));
    try s.send(key.down);
    try s.waitForText("2:1"); // the arrows are the caret's again
    try std.testing.expectEqual(@as(usize, 0), try rowCount(&s, 0, "q"));
}

test "the mouse drags a seam" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    const col = (try seamColumn(&s, 0)).?; // 0-based
    var press: [32]u8 = undefined;
    var drag: [32]u8 = undefined;
    var release: [32]u8 = undefined;
    const p = try std.fmt.bufPrint(&press, "\x1b[<0;{d};5M", .{col + 1});
    const m = try std.fmt.bufPrint(&drag, "\x1b[<32;{d};5M", .{61});
    const r = try std.fmt.bufPrint(&release, "\x1b[<0;{d};5m", .{61});
    try s.send(p);
    try s.send(m);
    try s.send(r);
    _ = try waitForSeam(&s, 0, seamNear);
    // the focus did not move and nothing was selected: typing goes in the caret
    try s.send("z");
    try s.waitForText("zalpha");
}

test "Alt+W is in the palette, and so are the panes' own actions" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.f1);
    try s.send("pane mode");
    try s.waitForText("Pane mode");
    try s.waitForText("Alt+W"); // its direct key
    try s.send("\r");
    try s.waitForText("Shift+Arrows"); // Enter runs it
}

/// How many rows of the screen contain `needle`.
fn rowsWith(s: *Session, needle: []const u8) !usize {
    var n: usize = 0;
    for (0..s.rows) |r| {
        if (try rowCount(s, r, needle) > 0) n += 1;
    }
    return n;
}

/// Waits until exactly `times` rows of the screen hold `needle`.
fn waitForRowsWith(s: *Session, needle: []const u8, times: usize) !void {
    const deadline = Session.nowMs() + 8000;
    while (Session.nowMs() < deadline) {
        if (try rowsWith(s, needle) == times) return;
        if (!try s.pump(50)) break;
    }
    s.dump();
    std.debug.print("{d} rows should hold {s}\n", .{ times, needle });
    return error.RowsNeverReached;
}

test "the pane's bar says the file on the left and the place on the right; the window's bar says the rest, with no background" {
    var d = try Dir.init(&.{ .{ "a.txt", "one\ntwo\nthree\n" }, .{ "b.txt", "x\n" } });
    defer d.deinit();
    var s = try Session.startIn(std.testing.allocator, 24, 80, d.path, &.{ "a.txt", "b.txt" });
    defer s.deinit();
    try s.send(key.down);
    try waitForRow(&s, status_row, "2:1  2 lines"); // b.txt's text and the empty line after its newline: the place is {line}:{col}  {total} lines
    const bar = try s.rowText(status_row);
    defer s.gpa.free(bar);
    try std.testing.expect(std.mem.startsWith(u8, bar, " b.txt")); // the name, on the left
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, bar, " "), "2 lines  Text  LF  Tab 4  All")); // the place, the file's facts, and where the view is
    try std.testing.expect(std.mem.indexOf(u8, bar, "[2/2]") == null); // the buffer's number is the window's
    try waitForRow(&s, global_row, "[2/2]");
    try s.send(key.leader);
    try waitForRow(&s, global_row, "LEADER");
    try std.testing.expect(std.mem.indexOf(u8, bar, "LEADER") == null);
    try s.send(key.escape);
}

test "the window's bar has no background of its own: it sits at the bottom as plain text" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    // the pane's bar is a band (reverse video or a tint), so the test sees a difference with the row under it
    var before = try s.screen();
    defer before.deinit(s.gpa);
    var pane_bar_filled = false;
    for (0..80) |x| pane_bar_filled = pane_bar_filled or before.filled(x, status_row);
    try std.testing.expect(pane_bar_filled);
    try s.send(key.leader);
    try waitForRow(&s, global_row, "LEADER");
    // the last row carries no background colour at all (the list above it covers the pane's bar)
    var sc = try s.screen();
    defer sc.deinit(s.gpa);
    for (0..80) |x| try std.testing.expect(!sc.filled(x, global_row));
    try s.send(key.escape);
}

test "each pane has its own status row: side by side they share the last row, each saying where its caret is" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.down);
    try waitForRow(&s, status_row, "2:1"); // the focused (right) pane
    try expectRow(&s, status_row, "1:1"); // the left pane's own
    try std.testing.expectEqual(@as(usize, 2), try rowCount(&s, status_row, " lines"));
    // the bars do not cross the seam: it goes through the status row too
    try std.testing.expectEqual(@as(usize, 1), try rowCount(&s, status_row, "\u{2502}"));
    // and the text rows reach the row above the status rows, not the status row
    try expectRow(&s, status_row - 1, "\u{2502}");
    // the mode's keys are a list over the bottom rows, like Alt+K's, and not text in the window's bar
    try s.send(key.alt_w);
    try s.waitForText("Shift+Arrows");
    try std.testing.expectEqual(@as(usize, 0), try rowCount(&s, global_row, "Shift+Arrows"));
    try s.send(key.escape);
}

test "stacked panes: the upper pane's status bar is the seam between them" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.down);
    // 22 rows of panes: the upper pane's bar is the row below it, the lower pane starts under the bar, and its own bar is the row above the window's
    try waitForRowsWith(&s, " lines", 2);
    try expectRow(&s, 0, "alpha");
    try waitForRowCount(&s, status_row, " lines", 1); // the lower pane's own bar
    try std.testing.expectEqual(@as(usize, 2), try rowsWith(&s, "alpha")); // both panes show their first line
    try std.testing.expect(!try s.screenHas("\u{2500}")); // no separate line: the bar is the seam
    // one pane again: the one bar at the bottom, as before
    try s.send(key.alt_w ++ "w");
    try waitForRowsWith(&s, " lines", 1);
    try waitForRowCount(&s, status_row, " lines", 1);
}

test "a prompt takes the window's last row; the panes' bars stay where they are" {
    var d = try Dir.init(&.{.{ "a.txt", pane_text }});
    defer d.deinit();
    var s = try paneSession(&d);
    defer s.deinit();
    try s.send(key.alt_w ++ key.right);
    try waitForRowCount(&s, 0, "alpha", 2);
    try s.send(key.ctrl_f);
    try s.waitForText("Find:");
    try expectRow(&s, global_row, "Find:");
    try std.testing.expectEqual(@as(usize, 2), try rowCount(&s, status_row, " lines"));
    try s.send(key.escape);
    try waitForRowCount(&s, status_row, " lines", 2);
    try std.testing.expectEqual(@as(usize, 0), try rowCount(&s, global_row, "Find:"));
}

// ---- the agent pane (left dock): docs/design-agents.md; the model is `keymap.agent_pane`, the thread is the runtime's ----

test "the leader has an agent menu on i, and its first entry opens the pane, which says there is no agent" {
    var s = try Session.start(std.testing.allocator, 24, 80);
    defer s.deinit();
    try s.send(key.leader);
    try s.waitForText("LEADER");
    try std.testing.expect(try s.screenHas("agent >"));
    try s.send("i");
    try s.waitForText("open or hide the agent pane");
    try s.send("o");
    try s.waitForText("no agent: set LCOD_ACP"); // the pane is open (its status row), the editor did not fail
    try s.send("hi"); // typing goes to the pane's prompt, not the buffer
    try s.waitForText("> hi");
    try s.send(key.escape); // idle: Esc gives the focus back
    try s.send("x"); // now it is the buffer's
    try s.waitForText("x");
}

test "a message streams the agent's answer into the pane with no further key" {
    var s = try Session.startWithEnv(std.testing.allocator, 24, 100, null, &.{}, "1:1", null, .{ "LCOD_ACP", acpCommand("chat") });
    defer s.deinit();
    try s.send(key.leader);
    try s.send("io");
    try s.waitForText("Agent Diff"); // the right dock is open (an empty prompt is not text on the screen)
    try s.send("hi\r");
    try s.waitForText("you: hi");
    try s.waitForText("Hello world"); // arrives on its own: the host wakes on the agent's pipe
    try s.waitForText("end_turn");
}

test "Esc stops a running turn and the pane says it was cancelled" {
    var s = try Session.startWithEnv(std.testing.allocator, 24, 100, null, &.{}, "1:1", null, .{ "LCOD_ACP", acpCommand("slow") });
    defer s.deinit();
    try s.send(key.leader);
    try s.send("io");
    try s.waitForText("Agent Diff"); // the right dock is open (an empty prompt is not text on the screen)
    try s.send("wait\r");
    try s.waitForText("working");
    try s.send(key.escape);
    try s.waitForText("cancelled");
    try s.waitForTextGone("working");
}

test "the agent menu's new thread empties the pane" {
    var s = try Session.startWithEnv(std.testing.allocator, 24, 100, null, &.{}, "1:1", null, .{ "LCOD_ACP", acpCommand("chat") });
    defer s.deinit();
    try s.send(key.leader);
    try s.send("io");
    try s.waitForText("Agent Diff"); // the right dock is open (an empty prompt is not text on the screen)
    try s.send("hi\r");
    try s.waitForText("Hello world");
    try s.send(key.leader);
    try s.send("in");
    try s.waitForTextGone("Hello world");
}

// ---- lcod --listen: a program that is not the user reads the running editor over its socket ----

const mp = protocol.msgpack;

/// A peer of the editor's socket, driven from the test: it sends a request and pumps the editor's terminal while it waits for the reply (an editor whose terminal nobody reads
/// would block in its own drawing and serve nobody).
const Peer = struct {
    stream: std.Io.net.Stream,
    raw: std.ArrayList(u8) = .empty,
    next_id: u32 = 1,

    fn connect(path: []const u8) !Peer {
        const address = try std.Io.net.UnixAddress.init(path);
        return .{ .stream = try address.connect(std.testing.io) };
    }

    fn close(p: *Peer, gpa: std.mem.Allocator) void {
        p.raw.deinit(gpa);
        p.stream.close(std.testing.io);
    }

    /// One request, `ext` with `op` and the MessagePack map `payload`, or the hello when `op` is null. The answer's payload (the hello has none), owned by the caller.
    fn call(p: *Peer, s: *Session, op: ?[]const u8, payload: []const u8) ![]u8 {
        const gpa = s.gpa;
        var w: mp.Writer = .{ .gpa = gpa };
        defer w.deinit();
        const id = p.next_id;
        p.next_id += 1;
        const body: protocol.Body = if (op) |name| .{ .ext = .{ .op = name, .payload = payload } } else .{ .hello = .{ .client = "pty-test" } };
        try protocol.codec.encode(.msgpack, &w, .{ .request = .{ .id = id, .body = body } });
        var wbuf: [1024]u8 = undefined;
        var out = p.stream.writer(std.testing.io, &wbuf);
        try out.interface.writeAll(w.bytes());
        try out.interface.flush();

        const deadline = Session.nowMs() + 8000;
        while (Session.nowMs() < deadline) {
            _ = try s.pump(10);
            if (try p.take(gpa, id)) |answer| return answer;
            var fds = [_]std.c.pollfd{.{ .fd = p.stream.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
            if (std.c.poll(&fds, 1, 0) <= 0) continue;
            var chunk: [4096]u8 = undefined;
            var data = [_][]u8{&chunk};
            const n = try p.stream.read(std.testing.io, &data);
            if (n == 0) return error.PeerClosed;
            try p.raw.appendSlice(gpa, chunk[0..n]);
        }
        return error.NoReply;
    }

    /// The reply with `id` among the bytes read, if it is all there.
    fn take(p: *Peer, gpa: std.mem.Allocator, id: u32) !?[]u8 {
        switch (protocol.codec.next(p.raw.items)) {
            .need_more => return null,
            .too_large => return error.FrameTooLarge,
            .frame => |f| {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const msg = try protocol.codec.decode(.msgpack, f.body, arena.allocator());
                const answer: []u8 = switch (msg) {
                    .reply => |r| blk: {
                        if (r.id != id) return error.UnexpectedReply;
                        switch (r.result) {
                            .ok => |ok| switch (ok) {
                                .ext => |e| break :blk try gpa.dupe(u8, e.payload),
                                else => break :blk try gpa.dupe(u8, ""),
                            },
                            .err => |e| {
                                std.debug.print("the editor refused: {s} {s}\n", .{ @tagName(e.code), e.text });
                                return error.Refused;
                            },
                        }
                    },
                    else => return error.UnexpectedMessage,
                };
                p.raw.replaceRangeAssumeCapacity(0, f.used, &.{});
                return answer;
            },
        }
    }
};

/// A MessagePack map of the given pairs: a string value for each name that has one, else a number.
fn packMap(gpa: std.mem.Allocator, pairs: anytype) ![]u8 {
    var w: mp.Writer = .{ .gpa = gpa };
    defer w.deinit();
    try w.map(pairs.len);
    inline for (pairs) |pair| {
        try w.str(pair[0]);
        switch (@typeInfo(@TypeOf(pair[1]))) {
            .pointer => try w.str(pair[1]),
            else => try w.uint(pair[1]),
        }
    }
    return gpa.dupe(u8, w.bytes());
}

/// The first value under `name`, anywhere in the MessagePack `payload` (maps and arrays are searched), as a number.
fn findUint(payload: []const u8, name: []const u8) ?u64 {
    var cur = mp.Cursor.init(payload);
    return searchUint(&cur, name) catch null;
}

fn searchUint(cur: *mp.Cursor, name: []const u8) mp.Error!?u64 {
    switch (try cur.peek()) {
        .map => {
            const n = try cur.readMapLen();
            for (0..n) |_| {
                const k = try cur.readStr();
                if (std.mem.eql(u8, k, name) and (try cur.peek()) == .uint) return try cur.readUint();
                if (try searchUint(cur, name)) |found| return found;
            }
        },
        .array => {
            const n = try cur.readArrayLen();
            for (0..n) |_| if (try searchUint(cur, name)) |found| return found;
        },
        else => try cur.skip(),
    }
    return null;
}

/// The first string under `name`, anywhere in `payload`.
fn findStr(payload: []const u8, name: []const u8) ?[]const u8 {
    var cur = mp.Cursor.init(payload);
    return searchStr(&cur, name) catch null;
}

fn searchStr(cur: *mp.Cursor, name: []const u8) mp.Error!?[]const u8 {
    switch (try cur.peek()) {
        .map => {
            const n = try cur.readMapLen();
            for (0..n) |_| {
                const k = try cur.readStr();
                if (std.mem.eql(u8, k, name) and (try cur.peek()) == .str) return try cur.readStr();
                if (try searchStr(cur, name)) |found| return found;
            }
        },
        .array => {
            const n = try cur.readArrayLen();
            for (0..n) |_| if (try searchStr(cur, name)) |found| return found;
        },
        else => try cur.skip(),
    }
    return null;
}

/// Where the running editor listens: the `socket=` line of the one `.info` file in `<runtime>/lcod`.
fn socketOf(gpa: std.mem.Allocator, runtime: []const u8) ![]u8 {
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/lcod", .{runtime});
    defer gpa.free(dir_path);
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, dir_path, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".info")) continue;
        const text = try dir.readFileAlloc(std.testing.io, entry.name, gpa, .limited(4096));
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "socket=")) return gpa.dupe(u8, line["socket=".len..]);
        }
    }
    return error.NoInfoFile;
}

test "lcod --listen: a peer reads the buffer the user is typing in, is told of a change, and quitting with it connected leaves no socket" {
    const gpa = std.testing.allocator;
    var d = try Dir.init(&.{ .{ ".git/HEAD", "ref: refs/heads/main\n" }, .{ "a.txt", "hello from the file\n" } }); // its own repository: the nearest one is the project, not the one above the test directory
    defer d.deinit();
    var runtime = try Dir.init(&.{});
    defer runtime.deinit();
    var s = try Session.startWithEnv(gpa, 24, 80, d.path, &.{ "--listen", "a.txt" }, "listening:", null, .{ "XDG_RUNTIME_DIR", runtime.path.ptr });
    defer s.deinit();

    const socket = try socketOf(gpa, runtime.path);
    defer gpa.free(socket);
    var peer = try Peer.connect(socket);
    defer peer.close(gpa);
    gpa.free(try peer.call(&s, null, ""));
    const session_args = try packMap(gpa, .{ .{ "name", "pty" }, .{ "kind", "script" } });
    defer gpa.free(session_args);
    gpa.free(try peer.call(&s, "session", session_args));

    const empty = try packMap(gpa, .{});
    defer gpa.free(empty);
    const buffers = try peer.call(&s, "buffers", empty);
    defer gpa.free(buffers);
    try std.testing.expectEqualStrings("a.txt", findStr(buffers, "path").?);
    const id = findUint(buffers, "id").?;

    const read_args = try packMap(gpa, .{.{ "buffer", id }});
    defer gpa.free(read_args);
    const first = try peer.call(&s, "read", read_args);
    defer gpa.free(first);
    try std.testing.expectEqualStrings("hello from the file\n", findStr(first, "text").?);
    const version = findUint(first, "version").?;

    // the user types; the peer is told, and reads the new text at a later version
    try s.send("Z");
    var told = false;
    const deadline = Session.nowMs() + 8000;
    while (!told and Session.nowMs() < deadline) {
        const since_args = try packMap(gpa, .{.{ "since", 0 }});
        defer gpa.free(since_args);
        const events = try peer.call(&s, "events", since_args);
        defer gpa.free(events);
        told = std.mem.indexOf(u8, events, "changed") != null;
    }
    try std.testing.expect(told);
    const second = try peer.call(&s, "read", read_args);
    defer gpa.free(second);
    try std.testing.expectEqualStrings("Zhello from the file\n", findStr(second, "text").?);
    try std.testing.expect(findUint(second, "version").? > version);

    // the editor quits with the peer still connected, promptly, and leaves nothing behind
    try s.send(key.ctrl_q);
    try s.waitForText("unsaved changes");
    try s.send("d");
    try std.testing.expectEqual(@as(u8, 0), try s.waitExit());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, socket, .{}));
}

test "lcod --listen with no usable runtime directory says so and still works" {
    var d = try Dir.init(&.{.{ "a.txt", "text\n" }});
    defer d.deinit();
    // an empty XDG_RUNTIME_DIR is as good as none (the test's own environment may have a real one)
    var s = try Session.startWithEnv(std.testing.allocator, 24, 80, d.path, &.{ "--listen", "a.txt" }, "not listening", null, .{ "XDG_RUNTIME_DIR", "" });
    defer s.deinit();
    try s.send("x"); // the editor works the same
    try s.waitForText("xtext");
}

/// Waits until `needle` is no longer on the screen (a text only the old state showed).
fn waitForTextGone(s: *Session, needle: []const u8) !void {
    const deadline = Session.nowMs() + 8000;
    while (Session.nowMs() < deadline) {
        if (!try s.screenHas(needle)) return;
        _ = try s.pump(50);
    }
    s.dump();
    std.debug.print("still on the screen: {s}\n", .{needle});
    return error.TextNeverWentAway;
}

test "lcod --listen: the bar says who is attached, the leader cuts the peers off and refuses new ones, resumes, and stops listening" {
    const gpa = std.testing.allocator;
    var d = try Dir.init(&.{ .{ ".git/HEAD", "ref: refs/heads/main\n" }, .{ "a.txt", "text\n" } }); // its own repository: the nearest one is the project, not the one above the test directory
    defer d.deinit();
    var runtime = try Dir.init(&.{});
    defer runtime.deinit();
    var s = try Session.startWithEnv(gpa, 24, 110, d.path, &.{ "--listen", "a.txt" }, "listening:", null, .{ "XDG_RUNTIME_DIR", runtime.path.ptr });
    defer s.deinit();
    try std.testing.expect(!try s.screenHas("AGENTS")); // listening, and nobody attached
    const socket = try socketOf(gpa, runtime.path);
    defer gpa.free(socket);
    const session_args = try packMap(gpa, .{ .{ "name", "pty-agent" }, .{ "kind", "agent" } });
    defer gpa.free(session_args);
    const empty = try packMap(gpa, .{});
    defer gpa.free(empty);

    var peer = try Peer.connect(socket);
    defer peer.close(gpa);
    gpa.free(try peer.call(&s, null, ""));
    gpa.free(try peer.call(&s, "session", session_args));
    try s.waitForText("AGENTS 1: pty-agent"); // the bar is drawn again when someone attaches, with no key pressed

    // the leader, i, d: every peer is cut off, and the editor keeps listening
    try s.send(key.leader);
    try s.send("i");
    try s.send("d");
    try s.waitForText("disconnected 1 program");
    if (peer.call(&s, "workspace", empty)) |answer| {
        gpa.free(answer);
        return error.PeerStillConnected;
    } else |_| {}
    try waitForTextGone(&s, "AGENTS 1");
    try s.waitForText("listening (paused)");

    // it refuses new connections, and says why: a program cannot walk straight back in
    var refused = try Peer.connect(socket);
    defer refused.close(gpa);
    try std.testing.expectError(error.Refused, refused.call(&s, null, ""));
    try std.testing.expect(!try s.screenHas("AGENTS"));
    // a second disconnect says it is already so
    try s.send(key.leader);
    try s.send("i");
    try s.send("d");
    try s.waitForText("already paused");

    // allowed again: a program attaches, and the chord that stops listening closes the socket
    try s.send(key.leader);
    try s.send("i");
    try s.send("r");
    try s.waitForText("agents may connect again");
    try waitForTextGone(&s, "(paused)");
    var again = try Peer.connect(socket);
    defer again.close(gpa);
    gpa.free(try again.call(&s, null, ""));
    const second_args = try packMap(gpa, .{ .{ "name", "second" }, .{ "kind", "agent" } });
    defer gpa.free(second_args);
    gpa.free(try again.call(&s, "session", second_args));
    try s.waitForText("AGENTS 1: second");
    try s.send(key.leader);
    try s.send("i");
    try s.send("s");
    try s.waitForText("stopped listening");
    try waitForTextGone(&s, "AGENTS 1");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, socket, .{}));
    // the editor is the same without it
    try s.send("x");
    try s.waitForText("xtext");
}

test "a name that is not text is not accepted from a peer, so it cannot reach the terminal through the bar" {
    const gpa = std.testing.allocator;
    var d = try Dir.init(&.{ .{ ".git/HEAD", "ref: refs/heads/main\n" }, .{ "a.txt", "text\n" } }); // its own repository: the nearest one is the project, not the one above the test directory
    defer d.deinit();
    var runtime = try Dir.init(&.{});
    defer runtime.deinit();
    var s = try Session.startWithEnv(gpa, 24, 110, d.path, &.{ "--listen", "a.txt" }, "listening:", null, .{ "XDG_RUNTIME_DIR", runtime.path.ptr });
    defer s.deinit();
    const socket = try socketOf(gpa, runtime.path);
    defer gpa.free(socket);
    var peer = try Peer.connect(socket);
    defer peer.close(gpa);
    gpa.free(try peer.call(&s, null, ""));
    const evil = try packMap(gpa, .{.{ "name", "x\x1b]0;owned\x07" }});
    defer gpa.free(evil);
    try std.testing.expectError(error.Refused, peer.call(&s, "session", evil));
    try std.testing.expect(!try s.screenHas("AGENTS"));
}

test "lcod --listen: what git ignores is not shared with a peer, though the editor has it open" {
    const gpa = std.testing.allocator;
    var d = try Dir.init(&.{ .{ ".git/HEAD", "ref: refs/heads/main\n" }, .{ ".gitignore", "secrets.yml\n*.local\n" }, .{ "secrets.yml", "key: 1\n" }, .{ "a.txt", "text\n" } });
    defer d.deinit();
    var runtime = try Dir.init(&.{});
    defer runtime.deinit();
    var s = try Session.startWithEnv(gpa, 24, 110, d.path, &.{ "--listen", "secrets.yml", "a.txt" }, "listening:", null, .{ "XDG_RUNTIME_DIR", runtime.path.ptr });
    defer s.deinit();
    const socket = try socketOf(gpa, runtime.path);
    defer gpa.free(socket);
    var peer = try Peer.connect(socket);
    defer peer.close(gpa);
    gpa.free(try peer.call(&s, null, ""));
    const session_args = try packMap(gpa, .{ .{ "name", "pty" }, .{ "kind", "script" } });
    defer gpa.free(session_args);
    gpa.free(try peer.call(&s, "session", session_args));
    const empty = try packMap(gpa, .{});
    defer gpa.free(empty);
    const buffers = try peer.call(&s, "buffers", empty);
    defer gpa.free(buffers);
    try std.testing.expectEqualStrings("a.txt", findStr(buffers, "path").?); // the first path found is the first buffer listed
    try std.testing.expect(std.mem.indexOf(u8, buffers, "secrets.yml") == null);
}
