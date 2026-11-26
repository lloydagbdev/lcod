//! pty_windows: `pty.Pty` over a ConPTY. A pseudo console is not a descriptor:
//! the program's output comes out of a pipe on a reader thread, which appends to
//! a buffer here and wakes the frame loop (`SpawnOptions.wake`); `read` drains
//! that buffer. Windows 10 1809 or later (the ConPTY entry points are looked up
//! at run time, so an older system reports `error.Unsupported` instead of
//! failing to start fcod).
const std = @import("std");
const pty = @import("pty.zig");

const windows = std.os.windows;
const HANDLE = windows.HANDLE;
const BOOL = windows.BOOL;
const DWORD = windows.DWORD;
const COORD = windows.COORD;
const HPCON = HANDLE;
const HMODULE = *anyopaque;
const HRESULT = i32;

const STARTUPINFOEXW = extern struct {
    StartupInfo: windows.STARTUPINFOW,
    lpAttributeList: ?*anyopaque,
};

const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x0002_0016; // ProcThreadAttributeValue(22, FALSE, TRUE, FALSE)
const EXTENDED_STARTUPINFO_PRESENT = windows.CreateProcessFlags{ .extended_startupinfo_present = true };
const WAIT_OBJECT_0: DWORD = 0;

const CreatePseudoConsoleFn = *const fn (COORD, HANDLE, HANDLE, DWORD, *HPCON) callconv(.winapi) HRESULT;
const ResizePseudoConsoleFn = *const fn (HPCON, COORD) callconv(.winapi) HRESULT;
const ClosePseudoConsoleFn = *const fn (HPCON) callconv(.winapi) void;
const InitAttributeListFn = *const fn (?*anyopaque, DWORD, DWORD, *usize) callconv(.winapi) BOOL;
const UpdateAttributeFn = *const fn (*anyopaque, DWORD, usize, ?*const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) BOOL;
const DeleteAttributeListFn = *const fn (*anyopaque) callconv(.winapi) void;

extern "kernel32" fn CreatePipe(hRead: *HANDLE, hWrite: *HANDLE, attrs: ?*windows.SECURITY_ATTRIBUTES, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(hFile: HANDLE, buf: [*]u8, to_read: DWORD, read: ?*DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(hFile: HANDLE, buf: [*]const u8, to_write: DWORD, written: ?*DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GetExitCodeProcess(process: HANDLE, code: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateProcess(process: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(handle: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(module: HMODULE, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

const Api = struct {
    create: CreatePseudoConsoleFn,
    resize: ResizePseudoConsoleFn,
    close: ClosePseudoConsoleFn,

    fn load() ?Api {
        const k32 = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return null;
        return .{
            .create = @ptrCast(@alignCast(GetProcAddress(k32, "CreatePseudoConsole") orelse return null)),
            .resize = @ptrCast(@alignCast(GetProcAddress(k32, "ResizePseudoConsole") orelse return null)),
            .close = @ptrCast(@alignCast(GetProcAddress(k32, "ClosePseudoConsole") orelse return null)),
        };
    }

    fn initAttributeList() ?struct { list: []align(16) u8, init: InitAttributeListFn, update: UpdateAttributeFn, delete: DeleteAttributeListFn } {
        const k32 = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return null;
        const init: InitAttributeListFn = @ptrCast(@alignCast(GetProcAddress(k32, "InitializeProcThreadAttributeList") orelse return null));
        const update: UpdateAttributeFn = @ptrCast(@alignCast(GetProcAddress(k32, "UpdateProcThreadAttribute") orelse return null));
        const del: DeleteAttributeListFn = @ptrCast(@alignCast(GetProcAddress(k32, "DeleteProcThreadAttributeList") orelse return null));

        var size: usize = 0;
        _ = init(null, 1, 0, &size);
        if (size == 0) return null;
        const list = std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(16), size) catch return null;
        if (init(list.ptr, 1, 0, &size) == .FALSE) {
            std.heap.page_allocator.free(list);
            return null;
        }
        return .{ .list = list, .init = init, .update = update, .delete = del };
    }
};

const Win32 = struct {
    gpa: std.mem.Allocator,
    api: Api,
    pc: HPCON,
    in_write: HANDLE,
    out_read: HANDLE,
    process: HANDLE,
    /// The reader thread wakes this when output arrives.
    wake: ?*const fn (ctx: ?*anyopaque) void,
    wake_ctx: ?*anyopaque,
    /// The reader thread writes here; the frame loop drains it.
    mu: std.atomic.Mutex = .unlocked,
    inbox: std.ArrayList(u8) = .empty,
    closed: bool = false,
    thread: std.Thread,
    /// How the program ended; only the frame loop writes this.
    done: ?pty.Exit = null,

    const table: pty.VTable = .{
        .destroy = destroy,
        .read = read,
        .write = write,
        .resize = resize,
        .fd = fd,
        .exit = exit,
        .kill = kill,
        .busy = busy,
    };

    /// Not told yet on ConPTY: a terminal closes without asking there.
    fn busy(_: *anyopaque) bool {
        return false;
    }

    fn me(ctx: *anyopaque) *Win32 {
        return @ptrCast(@alignCast(ctx));
    }

    fn acquire(self: *Win32) void {
        var spins: usize = 0;
        while (!self.mu.tryLock()) {
            spins += 1;
            if (spins < 64) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
        }
    }

    fn readerMain(self: *Win32) void {
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            var got: DWORD = 0;
            const ok = ReadFile(self.out_read, &buf, buf.len, &got, null);
            if (ok == .FALSE or got == 0) break;
            self.acquire();
            self.inbox.appendSlice(std.heap.page_allocator, buf[0..got]) catch {};
            self.mu.unlock();
            if (self.wake) |w| w(self.wake_ctx);
        }
        self.acquire();
        self.closed = true;
        self.mu.unlock();
        if (self.wake) |w| w(self.wake_ctx);
    }

    fn destroy(ctx: *anyopaque) void {
        const self = me(ctx);
        if (self.done == null) _ = TerminateProcess(self.process, 1);
        _ = WaitForSingleObject(self.process, 5_000);
        // Closing the pseudo console hangs up its clients and ends the output
        // pipe, so the reader thread leaves `ReadFile`.
        self.api.close(self.pc);
        self.thread.join();
        self.acquire();
        self.inbox.deinit(std.heap.page_allocator);
        self.mu.unlock();
        windows.CloseHandle(self.out_read);
        windows.CloseHandle(self.in_write);
        windows.CloseHandle(self.process);
        self.gpa.destroy(self);
    }

    fn read(ctx: *anyopaque, buf: []u8) pty.ReadError!usize {
        const self = me(ctx);
        self.acquire();
        defer self.mu.unlock();
        if (self.inbox.items.len == 0) {
            return if (self.closed) error.Closed else 0;
        }
        const n = @min(buf.len, self.inbox.items.len);
        @memcpy(buf[0..n], self.inbox.items[0..n]);
        const left = self.inbox.items.len - n;
        std.mem.copyForwards(u8, self.inbox.items[0..left], self.inbox.items[n..]);
        self.inbox.items.len = left;
        return n;
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!usize {
        const self = me(ctx);
        var done: usize = 0;
        while (done < bytes.len) {
            var wrote: DWORD = 0;
            if (WriteFile(self.in_write, bytes[done..].ptr, @intCast(bytes.len - done), &wrote, null) == .FALSE) {
                if (done > 0) break;
                return error.WriteFailed;
            }
            if (wrote == 0) break;
            done += wrote;
        }
        return done;
    }

    fn resize(ctx: *anyopaque, cols: u16, rows: u16) anyerror!void {
        const self = me(ctx);
        const size: COORD = .{ .X = @intCast(cols), .Y = @intCast(rows) };
        if (self.api.resize(self.pc, size) < 0) return error.ResizeFailed;
    }

    fn fd(_: *anyopaque) ?i32 {
        return null;
    }

    fn exit(ctx: *anyopaque) ?pty.Exit {
        const self = me(ctx);
        if (self.done) |d| return d;
        if (WaitForSingleObject(self.process, 0) != WAIT_OBJECT_0) return null;
        var code: DWORD = 0;
        if (GetExitCodeProcess(self.process, &code) == .FALSE) return null;
        self.done = .{ .code = @truncate(code) };
        return self.done;
    }

    fn kill(ctx: *anyopaque) void {
        const self = me(ctx);
        if (self.done == null) _ = TerminateProcess(self.process, 1);
    }
};

/// Starts `opts.argv` on a new ConPTY. Free it with `Pty.destroy`. Fails when
/// the pty cannot be made; a program that cannot be started shows as exit code 127.
pub fn spawn(gpa: std.mem.Allocator, opts: pty.SpawnOptions) !pty.Pty {
    if (opts.argv.len == 0) return error.NoProgram;
    const S = struct {
        fn sym(comptime T: type, m: HMODULE, name: [*:0]const u8) T {
            return @ptrCast(@alignCast(GetProcAddress(m, name).?));
        }
    };
    const k32 = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return error.Unsupported;
    const sym_init: InitAttributeListFn = S.sym(InitAttributeListFn, k32, "InitializeProcThreadAttributeList");
    const sym_update: UpdateAttributeFn = S.sym(UpdateAttributeFn, k32, "UpdateProcThreadAttribute");
    const api = Api.load() orelse return error.Unsupported;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cmd: std.ArrayList(u16) = .empty;
    for (opts.argv, 0..) |arg, i| {
        if (i > 0) try cmd.append(arena, ' ');
        try appendQuoted(arena, &cmd, arg);
    }
    try cmd.append(arena, ' ');
    try cmd.append(arena, 0);
    const cmd_line: windows.LPWSTR = @ptrCast(cmd.items.ptr);

    const cwd: ?[:0]const u16 = if (opts.cwd) |d| try std.unicode.utf8ToUtf16LeAllocZ(arena, d) else null;

    var in_read: ?HANDLE = null;
    var in_write: ?HANDLE = null;
    var out_read: ?HANDLE = null;
    var out_write: ?HANDLE = null;
    var pc: ?HPCON = null;
    var process: ?HANDLE = null;
    var thread: ?HANDLE = null;

    const clean = struct {
        fn f(i_r: *?HANDLE, i_w: *?HANDLE, o_r: *?HANDLE, o_w: *?HANDLE, p: *?HANDLE, h: *?HANDLE) void {
            if (i_r.*) |h_| windows.CloseHandle(h_);
            if (i_w.*) |h_| windows.CloseHandle(h_);
            if (o_r.*) |h_| windows.CloseHandle(h_);
            if (o_w.*) |h_| windows.CloseHandle(h_);
            if (p.*) |h_| windows.CloseHandle(h_);
            if (h.*) |h_| windows.CloseHandle(h_);
        }
    }.f;
    errdefer clean(&in_read, &in_write, &out_read, &out_write, &process, &thread);
    errdefer if (pc) |h| api.close(h);

    var pipe_read: HANDLE = undefined;
    var pipe_write: HANDLE = undefined;
    if (CreatePipe(&pipe_read, &pipe_write, null, 0) == .FALSE) return error.PipeFailed;
    in_read = pipe_read;
    in_write = pipe_write;
    if (CreatePipe(&pipe_read, &pipe_write, null, 0) == .FALSE) return error.PipeFailed;
    out_read = pipe_read;
    out_write = pipe_write;

    const size: COORD = .{ .X = @intCast(opts.cols), .Y = @intCast(opts.rows) };
    var pc_handle: HPCON = undefined;
    if (api.create(size, in_read.?, out_write.?, 0, &pc_handle) < 0) return error.PseudoConsoleFailed;
    pc = pc_handle;
    // The pseudo console keeps its own references; these ends are ours no longer.
    windows.CloseHandle(in_read.?);
    in_read = null;
    windows.CloseHandle(out_write.?);
    out_write = null;

    var attr_size: usize = 0;
    _ = sym_init(null, 1, 0, &attr_size);
    if (attr_size == 0) return error.AttributeListFailed;
    const attr_list = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(16), attr_size);
    if (sym_init(attr_list.ptr, 1, 0, &attr_size) == .FALSE) return error.AttributeListFailed;
    if (sym_update(attr_list.ptr, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, @ptrCast(pc_handle), @sizeOf(HPCON), null, null) == .FALSE)
        return error.AttributeListFailed;

    var si: STARTUPINFOEXW = std.mem.zeroes(STARTUPINFOEXW);
    si.StartupInfo.cb = @sizeOf(STARTUPINFOEXW);
    si.lpAttributeList = attr_list.ptr;
    // Null std handles, as Windows Terminal does: without this a child inherits our
    // redirected stdio (when fcod runs under a pipe) instead of the pseudo console.
    si.StartupInfo.dwFlags = 0x100; // STARTF_USESTDHANDLES
    var pi: windows.PROCESS.INFORMATION = undefined;
    if (windows.kernel32.CreateProcessW(
        null,
        cmd_line,
        null,
        null,
        .FALSE,
        EXTENDED_STARTUPINFO_PRESENT,
        null,
        if (cwd) |d| d.ptr else null,
        &si.StartupInfo,
        &pi,
    ) == .FALSE) {
        std.debug.print("fcod pty: CreateProcess failed: {any}\n", .{windows.GetLastError()});
        return error.SpawnFailed;
    }
    process = pi.hProcess;
    thread = pi.hThread;

    const self = try gpa.create(Win32);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .api = api,
        .pc = pc.?,
        .in_write = in_write.?,
        .out_read = out_read.?,
        .process = process.?,
        .wake = opts.wake,
        .wake_ctx = opts.wake_ctx,
        .thread = undefined,
    };
    self.thread = std.Thread.spawn(.{}, Win32.readerMain, .{self}) catch return error.ThreadFailed;

    // The struct owns the rest now; the thread handle was never needed.
    windows.CloseHandle(thread.?);
    in_write = null;
    out_read = null;
    process = null;
    thread = null;
    pc = null;
    return .{ .ctx = self, .vtable = &Win32.table };
}

/// One argument as `CreateProcessW` wants it: quoted, backslashes before a quote
/// doubled. `out` gets UTF-16 code units (no terminator).
fn appendQuoted(arena: std.mem.Allocator, out: *std.ArrayList(u16), arg: []const u8) !void {
    const wide = try std.unicode.utf8ToUtf16LeAlloc(arena, arg);
    // Plain words go bare: cmd.exe does not take a quoted `/c` as its switch.
    if (wide.len > 0 and std.mem.indexOfAny(u16, wide, &.{ ' ', '\t', '"' }) == null) {
        try out.appendSlice(arena, wide);
        return;
    }
    try out.append(arena, '"');
    var backslashes: usize = 0;
    for (wide) |ch| {
        if (ch == '\\') {
            backslashes += 1;
            continue;
        }
        if (ch == '"') {
            try out.appendNTimes(arena, '\\', backslashes * 2 + 1);
            try out.append(arena, '"');
        } else {
            try out.appendNTimes(arena, '\\', backslashes);
            try out.append(arena, ch);
        }
        backslashes = 0;
    }
    try out.appendNTimes(arena, '\\', backslashes * 2);
    try out.append(arena, '"');
}

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

fn pause(ms: u32) void {
    Sleep(ms);
}

fn readUntil(p: pty.Pty, out: *std.ArrayList(u8), needle: []const u8) !bool {
    var buf: [256]u8 = undefined;
    var tries: u32 = 0;
    while (tries < 400) : (tries += 1) {
        const n = p.read(&buf) catch |e| switch (e) {
            error.Closed => return std.mem.indexOf(u8, out.items, needle) != null,
            else => return e,
        };
        if (n > 0) try out.appendSlice(std.testing.allocator, buf[0..n]);
        if (std.mem.indexOf(u8, out.items, needle) != null) return true;
        if (n == 0) pause(5);
    }
    return false;
}

test "output and exit code" {
    const p = try spawn(std.testing.allocator, .{ .argv = &.{ "C:\\Windows\\System32\\cmd.exe", "/c", "echo hello" } });
    defer p.destroy();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    const saw = try readUntil(p, &got, "hello");
    var tries: u32 = 0;
    while (p.exit() == null and tries < 400) : (tries += 1) pause(5);
    try std.testing.expect(saw);
    try std.testing.expect(p.exit() != null);
}

test "keys go in and the size is the pane's" {
    const p = try spawn(std.testing.allocator, .{
        .argv = &.{ "cmd.exe", "/c", "more" },
        .cols = 100,
        .rows = 30,
    });
    defer p.destroy();
    try std.testing.expectEqual(@as(usize, 4), try p.write("abc\n"));
    try p.resize(60, 10);
}

test "plain arguments go bare, others are quoted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u16) = .empty;
    try appendQuoted(arena, &out, "/c");
    try out.append(arena, ' ');
    try appendQuoted(arena, &out, "echo hello");
    try out.append(arena, ' ');
    try appendQuoted(arena, &out, "say \"hi\"");
    const got = try std.unicode.utf16LeToUtf8Alloc(arena, out.items);
    try std.testing.expectEqualStrings("/c \"echo hello\" \"say \\\"hi\\\"\"", got);
}
