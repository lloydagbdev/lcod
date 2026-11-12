//! The Windows edge: a Win32 window carrying an OpenGL 3.3 core context, plus
//! the message pump and input, all through hand-written `extern` declarations
//! (std dropped user32/gdi32; the house style is manual externs). No windowing
//! library, no @cImport of windows.h.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("event.zig");

comptime {
    if (builtin.os.tag != .windows) @compileError("this is the Windows backend; it needs a Windows target");
}

/// One input event from the window system.
pub const Event = types.Event;
/// What a platform window is created with.
pub const Config = types.Config;
/// A keyboard key, named by US-QWERTY position.
pub const Key = types.Key;
/// A key event with modifiers and typed character.
pub const KeyEvent = types.KeyEvent;
/// Modifier keys held during an event.
pub const Mods = types.Mods;
/// A mouse button.
pub const MouseButton = types.MouseButton;
/// Press, repeat or release.
pub const Action = types.Action;
/// A width and height in pixels.
pub const Size = types.Size;

// ---- Win32 base types -------------------------------------------------------
const HWND = *opaque {};
const HINSTANCE = *opaque {};
const HDC = *opaque {};
const HGLRC = *opaque {};
const HMODULE = *opaque {};
const HICON = *opaque {};
const HCURSOR = *opaque {};
const HBRUSH = *opaque {};
const BOOL = c_int;
const UINT = c_uint;
const DWORD = u32;
const WORD = u16;
const ATOM = u16;
const LONG = i32;
const LRESULT = isize;
const WPARAM = usize;
const LPARAM = isize;

const POINT = extern struct { x: LONG, y: LONG };
const RECT = extern struct { left: LONG, top: LONG, right: LONG, bottom: LONG };

const WNDCLASSEXW = extern struct {
    cbSize: UINT,
    style: UINT,
    lpfnWndProc: ?*const fn (HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT,
    cbClsExtra: c_int,
    cbWndExtra: c_int,
    hInstance: HINSTANCE,
    hIcon: ?HICON,
    hCursor: ?HCURSOR,
    hbrBackground: ?HBRUSH,
    lpszMenuName: ?[*:0]const u16,
    lpszClassName: [*:0]const u16,
    hIconSm: ?HICON,
};

const MSG = extern struct {
    hwnd: ?HWND,
    message: UINT,
    wParam: WPARAM,
    lParam: LPARAM,
    time: DWORD,
    pt: POINT,
};

const PAINTSTRUCT = extern struct {
    hdc: ?HDC,
    fErase: BOOL,
    rcPaint: RECT,
    fRestore: BOOL,
    fIncUpdate: BOOL,
    rgbReserved: [32]u8,
};

const PIXELFORMATDESCRIPTOR = extern struct {
    nSize: WORD,
    nVersion: WORD,
    dwFlags: DWORD,
    iPixelType: u8,
    cColorBits: u8,
    cRedBits: u8,
    cRedShift: u8,
    cGreenBits: u8,
    cGreenShift: u8,
    cBlueBits: u8,
    cBlueShift: u8,
    cAlphaBits: u8,
    cAlphaShift: u8,
    cAccumBits: u8,
    cAccumRedBits: u8,
    cAccumGreenBits: u8,
    cAccumBlueBits: u8,
    cAccumAlphaBits: u8,
    cDepthBits: u8,
    cStencilBits: u8,
    cAuxBuffers: u8,
    iLayerType: u8,
    bReserved: u8,
    dwLayerMask: DWORD,
    dwVisibleMask: DWORD,
    dwDamageMask: DWORD,
};

// ---- user32 -----------------------------------------------------------------
extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) ATOM;
extern "user32" fn CreateWindowExW(
    DWORD,
    [*:0]const u16,
    [*:0]const u16,
    DWORD,
    c_int,
    c_int,
    c_int,
    c_int,
    ?HWND,
    ?*anyopaque,
    HINSTANCE,
    ?*anyopaque,
) callconv(.winapi) ?HWND;
extern "user32" fn DefWindowProcW(HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT;
extern "user32" fn DestroyWindow(HWND) callconv(.winapi) BOOL;
extern "user32" fn ShowWindow(HWND, c_int) callconv(.winapi) BOOL;
extern "user32" fn IsZoomed(HWND) callconv(.winapi) BOOL;
extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.winapi) BOOL;
extern "user32" fn SetWindowPos(HWND, ?HWND, c_int, c_int, c_int, c_int, UINT) callconv(.winapi) BOOL;
extern "user32" fn SetClassLongPtrW(HWND, c_int, isize) callconv(.winapi) usize;
extern "user32" fn SetCursor(?HCURSOR) callconv(.winapi) ?HCURSOR;
extern "user32" fn UpdateWindow(HWND) callconv(.winapi) BOOL;
extern "user32" fn GetDC(?HWND) callconv(.winapi) ?HDC;
extern "dwmapi" fn DwmSetWindowAttribute(HWND, DWORD, *const anyopaque, DWORD) callconv(.winapi) i32;
extern "advapi32" fn RegGetValueW(
    ?*anyopaque,
    ?[*:0]const u16,
    ?[*:0]const u16,
    DWORD,
    ?*DWORD,
    ?*anyopaque,
    ?*DWORD,
) callconv(.winapi) i32;
extern "user32" fn ReleaseDC(?HWND, HDC) callconv(.winapi) c_int;
extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) BOOL;
extern "user32" fn AdjustWindowRect(*RECT, DWORD, BOOL) callconv(.winapi) BOOL;
extern "user32" fn PeekMessageW(*MSG, ?HWND, UINT, UINT, UINT) callconv(.winapi) BOOL;
extern "user32" fn MsgWaitForMultipleObjectsEx(
    nCount: DWORD,
    pHandles: ?*const ?*anyopaque,
    dwMilliseconds: DWORD,
    dwWakeMask: DWORD,
    dwFlags: DWORD,
) callconv(.winapi) DWORD;
extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) BOOL;
extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
extern "user32" fn LoadCursorW(?HINSTANCE, ?*const anyopaque) callconv(.winapi) ?HCURSOR;
extern "user32" fn SetWindowLongPtrW(HWND, c_int, isize) callconv(.winapi) isize;
extern "user32" fn GetWindowLongPtrW(HWND, c_int) callconv(.winapi) isize;
extern "user32" fn SetLayeredWindowAttributes(HWND, u32, u8, u32) callconv(.winapi) BOOL;
const GWL_EXSTYLE: c_int = -20;
const WS_EX_LAYERED: usize = 0x00080000;
const LWA_ALPHA: u32 = 0x2;
extern "user32" fn GetKeyState(c_int) callconv(.winapi) i16;
extern "user32" fn SetWindowTextW(HWND, [*:0]const u16) callconv(.winapi) BOOL;
extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) BOOL;
extern "user32" fn GetCursorPos(*POINT) callconv(.winapi) BOOL;
extern "user32" fn ClientToScreen(HWND, *POINT) callconv(.winapi) BOOL;
extern "user32" fn WindowFromPoint(POINT) callconv(.winapi) ?HWND;
const HIMC = *opaque {};
extern "imm32" fn ImmGetContext(HWND) callconv(.winapi) ?HIMC;
extern "imm32" fn ImmReleaseContext(HWND, HIMC) callconv(.winapi) BOOL;
extern "imm32" fn ImmGetCompositionStringW(HIMC, u32, ?*anyopaque, u32) callconv(.winapi) i32;
extern "imm32" fn ImmSetCompositionWindow(HIMC, *const COMPOSITIONFORM) callconv(.winapi) BOOL;
extern "imm32" fn ImmSetCandidateWindow(HIMC, *const CANDIDATEFORM) callconv(.winapi) BOOL;
extern "imm32" fn ImmAssociateContextEx(HWND, ?HIMC, u32) callconv(.winapi) BOOL;
const COMPOSITIONFORM = extern struct { style: u32, pos: POINT, area: RECT };
const CANDIDATEFORM = extern struct { index: u32, style: u32, pos: POINT, area: RECT };
const CFS_POINT: u32 = 0x0002;
const CFS_CANDIDATEPOS: u32 = 0x0040;
const GCS_COMPSTR: u32 = 0x0008;
const GCS_CURSORPOS: u32 = 0x0080;
const GCS_RESULTSTR: u32 = 0x0800;
const IACE_DEFAULT: u32 = 0x0010;
extern "user32" fn TrackMouseEvent(*TRACKMOUSEEVENT) callconv(.winapi) BOOL;
extern "user32" fn SetProcessDpiAwarenessContext(?*anyopaque) callconv(.winapi) BOOL;
const TRACKMOUSEEVENT = extern struct { cb: u32, flags: u32, hwnd: ?HWND, hover: u32 };
const TME_LEAVE: u32 = 0x00000002;
/// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 is the handle -4.
const DPI_PER_MONITOR_V2: usize = @bitCast(@as(isize, -4));
extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.winapi) ?HDC;
extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.winapi) BOOL;

// ---- gdi32 ------------------------------------------------------------------
extern "gdi32" fn ChoosePixelFormat(HDC, *const PIXELFORMATDESCRIPTOR) callconv(.winapi) c_int;
extern "gdi32" fn SetPixelFormat(HDC, c_int, *const PIXELFORMATDESCRIPTOR) callconv(.winapi) BOOL;
extern "gdi32" fn SwapBuffers(HDC) callconv(.winapi) BOOL;
extern "gdi32" fn GetDeviceCaps(HDC, c_int) callconv(.winapi) c_int;
extern "gdi32" fn GetStockObject(c_int) callconv(.winapi) ?*anyopaque;

const BLACK_BRUSH = 4;

// ---- opengl32 / WGL ---------------------------------------------------------
extern "opengl32" fn wglCreateContext(HDC) callconv(.winapi) ?HGLRC;
extern "opengl32" fn wglMakeCurrent(?HDC, ?HGLRC) callconv(.winapi) BOOL;
extern "opengl32" fn wglDeleteContext(HGLRC) callconv(.winapi) BOOL;
extern "opengl32" fn wglGetProcAddress([*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "opengl32" fn glGetString(name: c_uint) callconv(.winapi) ?[*:0]const u8;

// ---- kernel32 ---------------------------------------------------------------
extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn CreateEventW(?*anyopaque, BOOL, BOOL, ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SetEvent(*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn CreateFileW(
    [*:0]const u16,
    DWORD,
    DWORD,
    ?*anyopaque,
    DWORD,
    DWORD,
    ?*anyopaque,
) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn ReadFile(*anyopaque, [*]u8, DWORD, *DWORD, ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GetFileSizeEx(*anyopaque, *i64) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(*anyopaque, [*]const u8, DWORD, *DWORD, ?*anyopaque) callconv(.winapi) BOOL;
extern "user32" fn OpenClipboard(?HWND) callconv(.winapi) BOOL;
extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
extern "user32" fn SetClipboardData(u32, ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.winapi) BOOL;
extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalLock(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GlobalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;

const GENERIC_WRITE = 0x40000000;
const CREATE_ALWAYS = 2;
const CF_UNICODETEXT = 13;
const GMEM_MOVEABLE = 0x0002;

const GENERIC_READ = 0x80000000;
const FILE_SHARE_READ = 0x00000001;
const OPEN_EXISTING = 3;
const FILE_ATTRIBUTE_NORMAL = 0x00000080;

/// Puts `text` (UTF-8) on the clipboard as CF_UNICODETEXT.
pub fn clipboardSetText(text: []const u8) !void {
    const w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, text);
    defer std.heap.page_allocator.free(w);

    const h = GlobalAlloc(GMEM_MOVEABLE, (w.len + 1) * @sizeOf(u16)) orelse return error.ClipboardFailed;
    const dst = GlobalLock(h) orelse {
        _ = GlobalFree(h);
        return error.ClipboardFailed;
    };
    const out: [*]u16 = @ptrCast(@alignCast(dst));
    @memcpy(out[0 .. w.len + 1], w[0 .. w.len + 1]);
    _ = GlobalUnlock(h);

    if (OpenClipboard(null) == 0) {
        _ = GlobalFree(h);
        return error.ClipboardFailed;
    }
    _ = EmptyClipboard();
    if (SetClipboardData(CF_UNICODETEXT, h) == null) {
        _ = GlobalFree(h);
        _ = CloseClipboard();
        return error.ClipboardFailed;
    }
    _ = CloseClipboard(); // success: the system owns `h` now
}

/// The clipboard's CF_UNICODETEXT as UTF-8, or null when it holds no text.
pub fn clipboardGetText(alloc: std.mem.Allocator) !?[]u8 {
    if (IsClipboardFormatAvailable(CF_UNICODETEXT) == 0) return null;
    if (OpenClipboard(null) == 0) return error.ClipboardFailed;
    defer _ = CloseClipboard();

    const h = GetClipboardData(CF_UNICODETEXT) orelse return null;
    const p = GlobalLock(h) orelse return null;
    defer _ = GlobalUnlock(h);

    const w: [*:0]const u16 = @ptrCast(@alignCast(p));
    return try std.unicode.utf16LeToUtf8Alloc(alloc, std.mem.span(w));
}

const PFNWGLCREATECONTEXTATTRIBSARBPROC = *const fn (HDC, ?HGLRC, [*]const c_int) callconv(.winapi) ?HGLRC;
const PFNWGLSWAPINTERVALEXTPROC = *const fn (c_int) callconv(.winapi) BOOL;

// ---- constants --------------------------------------------------------------
const CS_OWNDC = 0x0020;
const CS_HREDRAW = 0x0002;
const CS_VREDRAW = 0x0001;
const WS_OVERLAPPEDWINDOW = 0x00CF0000;
const CW_USEDEFAULT: c_int = @bitCast(@as(u32, 0x80000000));
const SW_SHOW = 5;
const PM_REMOVE = 1;
const QS_ALLINPUT = 0x04FF;
const INFINITE: DWORD = 0xFFFFFFFF;

const WM_SIZE = 0x0005;
const WM_PAINT = 0x000F;
const WM_CLOSE = 0x0010;
const WM_QUIT = 0x0012;
const WM_ERASEBKGND = 0x0014;
const WM_KEYDOWN = 0x0100;
const WM_KEYUP = 0x0101;
const WM_CHAR = 0x0102;
const WM_SYSKEYDOWN = 0x0104;
const WM_SYSKEYUP = 0x0105;
const WM_SYSCHAR = 0x0106;
const WM_MOUSEMOVE = 0x0200;
const WM_LBUTTONDOWN = 0x0201;
const WM_LBUTTONUP = 0x0202;
const WM_RBUTTONDOWN = 0x0204;
const WM_RBUTTONUP = 0x0205;
const WM_MBUTTONDOWN = 0x0207;
const WM_MBUTTONUP = 0x0208;
const WM_MOUSEWHEEL = 0x020A;
const WM_DPICHANGED = 0x02E0;
const WM_MOUSELEAVE = 0x02A3;
const WM_SETCURSOR = 0x0020;
const WM_IME_STARTCOMPOSITION = 0x010D;
const WM_IME_ENDCOMPOSITION = 0x010E;
const WM_IME_COMPOSITION = 0x010F;
const HTCLIENT = 1;
const WM_SETTINGCHANGE = 0x001A;
const WM_ENTERSIZEMOVE = 0x0231;
const WM_EXITSIZEMOVE = 0x0232;
const GWLP_USERDATA = -21;

const IDC_ARROW = 32512;
const LOGPIXELSY = 90;

const PFD_DOUBLEBUFFER = 0x00000001;
const PFD_DRAW_TO_WINDOW = 0x00000004;
const PFD_SUPPORT_OPENGL = 0x00000020;
const PFD_TYPE_RGBA = 0;
const PFD_MAIN_PLANE = 0;

const WGL_CONTEXT_MAJOR_VERSION_ARB = 0x2091;
const WGL_CONTEXT_MINOR_VERSION_ARB = 0x2092;
const WGL_CONTEXT_PROFILE_MASK_ARB = 0x9126;
const WGL_CONTEXT_CORE_PROFILE_BIT_ARB = 0x00000001;

const VK_BACK = 0x08;
const VK_TAB = 0x09;
const VK_RETURN = 0x0D;
const VK_SHIFT = 0x10;
const VK_CONTROL = 0x11;
const VK_MENU = 0x12;
const VK_ESCAPE = 0x1B;
const VK_SPACE = 0x20;
const VK_PRIOR = 0x21;
const VK_NEXT = 0x22;
const VK_END = 0x23;
const VK_HOME = 0x24;
const VK_LEFT = 0x25;
const VK_UP = 0x26;
const VK_RIGHT = 0x27;
const VK_DOWN = 0x28;
const VK_INSERT = 0x2D;
const VK_DELETE = 0x2E;
const VK_0 = 0x30;
const VK_9 = 0x39;
const VK_A = 0x41;
const VK_Z = 0x5A;
const VK_OEM_MINUS = 0xBD;
const VK_OEM_PLUS = 0xBB;
const VK_OEM_COMMA = 0xBC;
const VK_F1 = 0x70;
const VK_F4 = 0x73;
const VK_F12 = 0x7B;
const VK_ADD = 0x6B;
const VK_SUBTRACT = 0x6D;

const class_name_w = [_:0]u16{ 'g', 'r', 'i', 's', '_', 'w', 'i', 'n', 'd', 'o', 'w' };

var wglCreateContextAttribsARB: ?PFNWGLCREATECONTEXTATTRIBSARBPROC = null;
var wglSwapIntervalEXT: ?PFNWGLSWAPINTERVALEXTPROC = null;

fn wglProc(name: [*:0]const u8) ?*const anyopaque {
    const p = wglGetProcAddress(name) orelse return null;
    // wglGetProcAddress returns 1/2/3/-1 for a missing entry point; casting
    // those to a function pointer and calling it is a crash.
    const v = @intFromPtr(p);
    if (v == 1 or v == 2 or v == 3 or v == @as(usize, @bitCast(@as(isize, -1)))) return null;
    return p;
}

/// Blocks until a message is queued for this thread or `timeout_ms` passes
/// (`null` = forever). This is what keeps an idle window at ~0% CPU: the thread
/// sleeps in the kernel instead of polling.
pub fn waitForMessage(timeout_ms: ?u32) void {
    const ms: DWORD = if (timeout_ms) |t| t else INFINITE;
    // The wake event is one more thing the wait ends on (`wake` from another thread).
    const handles = [1]?*anyopaque{g_wake_event};
    if (g_wake_event != null) {
        _ = MsgWaitForMultipleObjectsEx(1, &handles[0], ms, QS_ALLINPUT, 0);
    } else {
        _ = MsgWaitForMultipleObjectsEx(0, null, ms, QS_ALLINPUT, 0);
    }
}

/// An auto-reset event, made with the first window (before another thread can wake).
var g_wake_event: ?*anyopaque = null;

/// Wakes a `waitForMessage` from any thread.
pub fn wake() void {
    if (g_wake_event) |e| _ = SetEvent(e);
}

/// The composition in progress, drawn by the app at its caret (the input method's own
/// composition window is not shown).
pub fn imePreedit(win: *Window) ?types.Preedit {
    if (win.preedit_len == 0) return null;
    const cur: i32 = win.preedit_cursor;
    return .{ .text = win.preedit_buf[0..win.preedit_len], .cursor_begin = cur, .cursor_end = cur };
}
/// Where the caret is, so the candidate list opens beside it.
pub fn setImeRect(win: *Window, x: f32, y: f32, w: f32, h: f32) void {
    _ = w;
    win.ime_x = @intFromFloat(@round(x));
    win.ime_y = @intFromFloat(@round(y));
    win.ime_h = @intFromFloat(@round(h));
    win.placeImeWindows();
}
/// Off while no text field has focus: no input method then (typing a letter must stay a key),
/// and on again with the default context.
pub fn setImeEnabled(win: *Window, on: bool) void {
    _ = ImmAssociateContextEx(win.hwnd, null, if (on) IACE_DEFAULT else 0);
}

/// UTF-16 `units` into `out` as UTF-8 (cut at a whole character when it does not fit), and
/// where the UTF-16 index `caret` falls in the result, in bytes (-1 when `caret` is not
/// inside). Returns the byte count.
pub fn compositionToUtf8(units: []const u16, caret: i32, out: []u8, caret_out: *i32) usize {
    var n: usize = 0;
    var i: usize = 0;
    caret_out.* = -1;
    while (i < units.len) {
        if (caret >= 0 and i == @as(usize, @intCast(caret))) caret_out.* = @intCast(n);
        const hi = units[i];
        var cp: u21 = hi;
        var step: usize = 1;
        if (hi >= 0xD800 and
            hi < 0xDC00 and
            i + 1 < units.len and
            units[i + 1] >= 0xDC00 and
            units[i + 1] < 0xE000)
        {
            cp = 0x10000 + ((@as(u21, hi) - 0xD800) << 10) + (units[i + 1] - 0xDC00);
            step = 2;
        } else if (hi >= 0xD800 and hi < 0xE000) {
            cp = 0xFFFD; // a lone surrogate
        }
        const len = std.unicode.utf8CodepointSequenceLength(cp) catch 3;
        if (n + len > out.len) break;
        _ = std.unicode.utf8Encode(cp, out[n..]) catch break;
        n += len;
        i += step;
    }
    if (caret >= 0 and
        caret_out.* < 0 and
        @as(usize, @intCast(caret)) >= units.len) caret_out.* = @intCast(n);
    return n;
}

/// True once after the window needs repainting (a `WM_PAINT`).
pub fn takeRefreshRequested(win: *Window) bool {
    const r = win.refresh;
    win.refresh = false;
    return r;
}

// ---- clipboard --------------------------------------------------------------
var g_clip: [65536]u8 = undefined;

/// The clipboard's text, valid until the next call. Null when it holds none.
pub fn clipboardText(win: *Window) ?[]const u8 {
    _ = win;
    const t = (clipboardGetText(std.heap.page_allocator) catch return null) orelse return null;
    defer std.heap.page_allocator.free(t);
    const n = @min(t.len, g_clip.len);
    @memcpy(g_clip[0..n], t[0..n]);
    return g_clip[0..n];
}

/// Replaces the clipboard text.
pub fn setClipboardText(win: *Window, text: []const u8) void {
    _ = win;
    clipboardSetText(text) catch {};
}

/// Windows has no primary selection.
pub fn primaryText(win: *Window) ?[]const u8 {
    _ = win;
    return null;
}
/// Replaces the primary-selection text.
pub fn setPrimaryText(win: *Window, text: []const u8) void {
    _ = .{ win, text };
}

/// True when the user's apps theme is dark (`AppsUseLightTheme` is 0 in the registry); light
/// when it cannot be read.
fn systemIsDark() bool {
    const HKEY_CURRENT_USER: ?*anyopaque = @ptrFromInt(0x80000001);
    const RRF_RT_REG_DWORD = 0x10;
    var value: DWORD = 1;
    var size: DWORD = @sizeOf(DWORD);
    const rc = RegGetValueW(
        HKEY_CURRENT_USER,
        std.unicode.utf8ToUtf16LeStringLiteral(
            "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
        ),
        std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme"),
        RRF_RT_REG_DWORD,
        null,
        &value,
        &size,
    );
    return rc == 0 and value == 0;
}

/// Makes the system title bar and frame follow the system's dark or light theme.
fn applyThemeToFrame(hwnd: HWND) void {
    const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    const dark: BOOL = @intFromBool(systemIsDark());
    _ = DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, @sizeOf(BOOL));
}

/// The first window's GL context, which every later window draws with (see `Window.create`).
var g_glrc: ?HGLRC = null;

/// Whether `Window.create` has registered the window class (once per process).
var g_class_registered = false;

/// The platform window behind the common `Window` surface.
pub const Window = struct {
    hwnd: HWND,
    hdc: ?HDC = null,
    glrc: ?HGLRC = null,
    /// False for a window that draws with the first window's context: it must not delete it.
    owns_glrc: bool = true,
    width: c_int = 0,
    height: c_int = 0,
    dpi_scale: f32 = 1.0,
    /// A WM_MOUSELEAVE is asked for and has not come yet (it is one-shot, so each move asks
    /// again when it has).
    tracking_leave: bool = false,
    /// The cursor the app asked for. The class is shared by every window, so it is not the
    /// class's cursor: each window answers WM_SETCURSOR with its own, and only the window under
    /// the pointer is ever told to change it.
    cursor: ?HCURSOR = null,
    /// The composition in progress, as UTF-8 (what `imePreedit` lends), and the caret inside it
    /// in bytes (-1: none).
    preedit_buf: [1024]u8 = undefined,
    preedit_len: usize = 0,
    preedit_cursor: i32 = -1,
    /// Where the app's caret is (client pixels), for the input method's windows.
    ime_x: i32 = 0,
    ime_y: i32 = 0,
    ime_h: i32 = 0,
    refresh: bool = false,
    events: [256]Event = undefined,
    event_len: usize = 0,
    pending_high_surrogate: u16 = 0,
    frame_cb: ?*const fn (?*anyopaque) void = null,
    frame_ctx: ?*anyopaque = null,
    last_size_ms: u64 = 0,
    last_present_ms: u64 = 0,
    /// A size/move gesture (border drag, title-bar move) is in progress.
    size_moving: bool = false,

    pub fn render(self: *Window) void {
        if (self.frame_cb) |cb| cb(self.frame_ctx);
    }

    pub fn create(cfg: Config) !Window {
        if (g_wake_event == null) g_wake_event = CreateEventW(null, 0, 0, null);
        const inst: HINSTANCE = @ptrCast(GetModuleHandleW(null) orelse return error.WindowCreationFailed);

        var wc: WNDCLASSEXW = std.mem.zeroes(WNDCLASSEXW);
        wc.cbSize = @sizeOf(WNDCLASSEXW);
        wc.style = CS_OWNDC | CS_HREDRAW | CS_VREDRAW;
        wc.lpfnWndProc = &wndProc;
        wc.hInstance = inst;
        wc.hCursor = LoadCursorW(null, @ptrFromInt(IDC_ARROW));
        // Erase unpainted areas black (apps usually draw dark); without a brush the
        // client shows the system default (white) before the first GL frame.
        wc.hbrBackground = if (GetStockObject(BLACK_BRUSH)) |b| @ptrCast(b) else null;
        wc.lpszClassName = &class_name_w;
        // Per-monitor aware, before the first window: otherwise the system scales the window as
        // a bitmap on a screen of another scale. Refused (already set by a manifest, or an older
        // Windows): fine, it stays as it was.
        _ = SetProcessDpiAwarenessContext(@ptrFromInt(DPI_PER_MONITOR_V2));
        // the class is registered once for the process: a second window finds it there, and registering it again fails, which is how the second
        // window used to fail to open
        if (!g_class_registered) {
            if (RegisterClassExW(&wc) == 0) return error.WindowCreationFailed;
            g_class_registered = true;
        }

        var rect = RECT{ .left = 0, .top = 0, .right = cfg.width, .bottom = cfg.height };
        _ = AdjustWindowRect(&rect, WS_OVERLAPPEDWINDOW, 0);

        const title = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, cfg.title);
        defer std.heap.page_allocator.free(title);

        const hwnd = CreateWindowExW(
            0,
            &class_name_w,
            title.ptr,
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            rect.right - rect.left,
            rect.bottom - rect.top,
            null,
            null,
            inst,
            null,
        ) orelse return error.WindowCreationFailed;

        var self = Window{ .hwnd = hwnd };
        self.hdc = GetDC(hwnd);
        applyThemeToFrame(hwnd);

        if (cfg.gl) {
            const hdc = self.hdc.?;

            var pfd: PIXELFORMATDESCRIPTOR = std.mem.zeroes(PIXELFORMATDESCRIPTOR);
            pfd.nSize = @sizeOf(PIXELFORMATDESCRIPTOR);
            pfd.nVersion = 1;
            pfd.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
            pfd.iPixelType = PFD_TYPE_RGBA;
            pfd.cColorBits = 32;
            pfd.cDepthBits = 24;
            pfd.cAlphaBits = 8;
            pfd.iLayerType = PFD_MAIN_PLANE;

            const pf = ChoosePixelFormat(hdc, &pfd);
            if (pf == 0 or SetPixelFormat(hdc, pf, &pfd) == 0) return error.WindowCreationFailed;

            // A later window draws with the first one's context: the renderer's shaders, buffers
            // and textures live there, and a context of its own would be empty (a black
            // window). Every window has the same pixel format, which is what makes this legal.
            if (g_glrc) |shared| {
                if (wglMakeCurrent(hdc, shared) == 0) return error.WindowCreationFailed;
                self.glrc = shared;
                self.owns_glrc = false;
                self.dpi_scale = @as(f32, @floatFromInt(GetDeviceCaps(hdc, LOGPIXELSY))) / 96.0;
                self.updateClientSize();
                self.setOpacity(cfg.opacity);
                _ = ShowWindow(hwnd, SW_SHOW);
                _ = UpdateWindow(hwnd);
                return self;
            }

            // A throwaway legacy context so wglGetProcAddress works, then (only
            // when the default is older than 3.3) a core context. The default is
            // usually already a modern compatibility profile (this Intel UHD
            // reports 4.6); using it as-is saves the second context's tens of MB.
            const legacy = wglCreateContext(hdc) orelse return error.WindowCreationFailed;
            if (wglMakeCurrent(hdc, legacy) == 0) return error.WindowCreationFailed;

            wglCreateContextAttribsARB = @ptrCast(wglProc("wglCreateContextAttribsARB"));
            wglSwapIntervalEXT = @ptrCast(wglProc("wglSwapIntervalEXT"));

            var ctx = legacy;
            if (!glVersionAtLeast(3, 3)) {
                if (wglCreateContextAttribsARB) |create_attribs| {
                    const attribs = [_]c_int{
                        WGL_CONTEXT_MAJOR_VERSION_ARB, 3,
                        WGL_CONTEXT_MINOR_VERSION_ARB, 3,
                        WGL_CONTEXT_PROFILE_MASK_ARB,  WGL_CONTEXT_CORE_PROFILE_BIT_ARB,
                        0,
                    };
                    if (create_attribs(hdc, null, &attribs)) |core| {
                        _ = wglMakeCurrent(null, null);
                        _ = wglDeleteContext(legacy);
                        ctx = core;
                    }
                }
            }
            _ = wglMakeCurrent(hdc, ctx);
            self.glrc = ctx;
            g_glrc = ctx;
        }

        if (self.hdc) |hdc| {
            self.dpi_scale = @as(f32, @floatFromInt(GetDeviceCaps(hdc, LOGPIXELSY))) / 96.0;
        }
        self.updateClientSize();
        self.setOpacity(cfg.opacity);

        _ = ShowWindow(hwnd, SW_SHOW);
        _ = UpdateWindow(hwnd);
        return self;
    }

    /// Records this window's address for the wndProc. Call once the `Window`
    /// lives at its final address (after `create` returns): the wndProc looks it
    /// up from `GWLP_USERDATA`, and a pointer captured inside `create` would
    /// dangle (that window was a by-value local).
    pub fn claim(self: *Window) void {
        _ = SetWindowLongPtrW(self.hwnd, GWLP_USERDATA, @bitCast(@as(usize, @intFromPtr(self))));
    }

    /// Binds this window's surface to the context: what the renderer draws and swaps from now on
    /// is this window.
    pub fn makeCurrent(self: *Window) void {
        if (self.glrc) |g| _ = wglMakeCurrent(self.hdc, g);
    }

    pub fn destroy(self: *Window) void {
        if (self.glrc) |g| {
            _ = wglMakeCurrent(null, null);
            if (self.owns_glrc) {
                _ = wglDeleteContext(g);
                if (g_glrc == g) g_glrc = null;
            }
        }
        if (self.hdc) |h| _ = ReleaseDC(self.hwnd, h);
        _ = DestroyWindow(self.hwnd);
    }

    /// The raw `HWND` / `HDC` for the renderer backend (opaque to them).
    pub fn hwndPtr(self: *Window) ?*anyopaque {
        return @ptrCast(self.hwnd);
    }

    pub fn setVsync(self: *Window, interval: c_int) void {
        _ = self;
        if (wglSwapIntervalEXT) |f| _ = f(interval);
    }

    /// Whole-window opacity through a layered window (`WS_EX_LAYERED`, which an OpenGL window
    /// can be since Windows 8). Fully opaque takes the layered style off again, so an opaque
    /// window costs nothing.
    pub fn setOpacity(self: *Window, opacity: f32) void {
        const ex = GetWindowLongPtrW(self.hwnd, GWL_EXSTYLE);
        const layered: isize = WS_EX_LAYERED;
        if (opacity >= 0.999) {
            if (ex & layered != 0) _ = SetWindowLongPtrW(self.hwnd, GWL_EXSTYLE, ex & ~layered);
            return;
        }
        if (ex & layered == 0) _ = SetWindowLongPtrW(self.hwnd, GWL_EXSTYLE, ex | layered);
        const alpha: u8 = @intFromFloat(@round(std.math.clamp(opacity, 0.0, 1.0) * 255.0));
        _ = SetLayeredWindowAttributes(self.hwnd, 0, alpha, LWA_ALPHA);
    }

    /// No-op on Windows (decorations come from the window manager).
    /// The system draws the frame.
    pub fn serverDecorations(_: *const Window) bool {
        return true;
    }

    pub fn setDecorations(self: *Window, on: bool) void {
        _ = self;
        _ = on;
    }

    // ---- window controls (no frameless mode here yet: the system frame stays) --
    /// Systems that hand the pointer over for a move or resize: not on Windows
    /// yet (a frameless window needs its own frame handling).
    pub fn beginMove(self: *Window) bool {
        _ = self;
        return false;
    }
    pub fn beginResize(self: *Window, edge: types.Edge) bool {
        _ = self;
        _ = edge;
        return false;
    }
    pub fn minimize(self: *Window) void {
        _ = ShowWindow(self.hwnd, 6); // SW_MINIMIZE
    }
    pub fn setMaximized(self: *Window, on: bool) void {
        _ = ShowWindow(self.hwnd, if (on) 3 else 9); // SW_MAXIMIZE / SW_RESTORE
    }
    pub fn isMaximized(self: *Window) bool {
        return IsZoomed(self.hwnd) != 0;
    }
    /// The top-left of the client area on the screen (as on X11), which is what the drag between
    /// windows measures from. With a system frame this is not `GetWindowRect`'s corner, and
    /// `setPosition` still wants that outer corner.
    pub fn position(self: *Window) types.Pos {
        var pt = POINT{ .x = 0, .y = 0 };
        if (ClientToScreen(self.hwnd, &pt) == 0) return .{ .x = 0, .y = 0 };
        return .{ .x = pt.x, .y = pt.y };
    }
    /// The pointer on the screen, whatever window it is over.
    pub fn pointerOnScreen(self: *Window) ?types.Pos {
        _ = self;
        var pt: POINT = undefined;
        if (GetCursorPos(&pt) == 0) return null;
        return .{ .x = pt.x, .y = pt.y };
    }
    pub fn setPosition(self: *Window, x: c_int, y: c_int) void {
        // SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
        _ = SetWindowPos(self.hwnd, null, x, y, 0, 0, 0x0001 | 0x0004 | 0x0010);
    }
    /// The client size, as `Config.width` / `height` are.
    pub fn setSize(self: *Window, w: c_int, h: c_int) void {
        var rect = RECT{ .left = 0, .top = 0, .right = @max(1, w), .bottom = @max(1, h) };
        _ = AdjustWindowRect(&rect, WS_OVERLAPPEDWINDOW, 0);
        // SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE
        _ = SetWindowPos(
            self.hwnd,
            null,
            0,
            0,
            rect.right - rect.left,
            rect.bottom - rect.top,
            0x0002 | 0x0004 | 0x0010,
        );
    }
    pub fn setCursor(self: *Window, shape: types.Cursor) void {
        const id: usize = switch (shape) {
            .default => 32512, // IDC_ARROW
            .pointer => 32649, // IDC_HAND
            .text => 32513, // IDC_IBEAM
            .crosshair => 32515, // IDC_CROSS
            .resize_h => 32644, // IDC_SIZEWE
            .resize_v => 32645, // IDC_SIZENS
            .move => 32646, // IDC_SIZEALL
            .not_allowed => 32648, // IDC_NO
            .resize_nwse => 32642, // IDC_SIZENWSE
            .resize_nesw => 32643, // IDC_SIZENESW
        };
        const cur = LoadCursorW(null, @ptrFromInt(id)) orelse return;
        self.cursor = cur;
        // change what the pointer shows now only if it is over this window's client area (and
        // not under another window)
        var pt: POINT = undefined;
        if (GetCursorPos(&pt) == 0) return;
        if (WindowFromPoint(pt) != self.hwnd) return;
        var rc: RECT = undefined;
        var origin = POINT{ .x = 0, .y = 0 };
        if (GetClientRect(self.hwnd, &rc) == 0 or ClientToScreen(self.hwnd, &origin) == 0) return;
        if (pt.x < origin.x or
            pt.y < origin.y or
            pt.x >= origin.x + rc.right or
            pt.y >= origin.y + rc.bottom) return;
        _ = SetCursor(cur);
    }

    /// Sets the window title.
    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        var buf: [512]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], title) catch return;
        buf[n] = 0;
        _ = SetWindowTextW(self.hwnd, buf[0..n :0].ptr);
    }

    pub fn updateClientSize(self: *Window) void {
        var rc: RECT = undefined;
        if (GetClientRect(self.hwnd, &rc) != 0) {
            self.width = rc.right - rc.left;
            self.height = rc.bottom - rc.top;
        }
    }

    /// Processes all pending messages of the thread (those of every window, each into its own
    /// `events`). Returns false once the process is quitting. The caller reads
    /// `self.events[0..self.event_len]` and then sets `event_len` to 0.
    pub fn pump(self: *Window) bool {
        _ = self; // the messages go to the windows they are for, not to this one
        // The events are not cleared here: the pump takes the messages of every window of the
        // thread, so one window's pump fills the lists of the others, which clear their own
        // after they have taken them (`Window.poll`). Clearing here lost a second window's
        // events, its close among them.
        var msg: MSG = undefined;
        while (PeekMessageW(&msg, null, 0, 0, PM_REMOVE) != 0) {
            if (msg.message == WM_QUIT) return false;
            _ = TranslateMessage(&msg);
            _ = DispatchMessageW(&msg);
        }
        return true;
    }

    fn push(self: *Window, e: Event) void {
        if (self.event_len < self.events.len) {
            self.events[self.event_len] = e;
            self.event_len += 1;
        }
    }

    fn onSize(self: *Window) void {
        self.updateClientSize();
        self.last_size_ms = GetTickCount64();
        self.push(.{ .resize = .{ .w = self.width, .h = self.height } });
    }

    fn onKey(self: *Window, vk: u32, up: bool) void {
        const key = vkToKey(vk) orelse return;
        self.push(.{ .key = .{
            .key = key,
            .mods = currentMods(),
            .action = if (up) .release else .press,
        } });
    }

    /// Puts the input method's composition and candidate windows at the app's caret.
    fn placeImeWindows(self: *Window) void {
        const himc = ImmGetContext(self.hwnd) orelse return;
        defer _ = ImmReleaseContext(self.hwnd, himc);
        const at = POINT{ .x = self.ime_x, .y = self.ime_y };
        const comp = COMPOSITIONFORM{ .style = CFS_POINT, .pos = at, .area = std.mem.zeroes(RECT) };
        _ = ImmSetCompositionWindow(himc, &comp);
        const cand = CANDIDATEFORM{
            .index = 0,
            .style = CFS_CANDIDATEPOS,
            .pos = .{ .x = self.ime_x, .y = self.ime_y + self.ime_h },
            .area = std.mem.zeroes(RECT),
        };
        _ = ImmSetCandidateWindow(himc, &cand);
    }

    /// Takes the composition string and caret from the input method into `preedit_buf`.
    fn readComposition(self: *Window) void {
        const himc = ImmGetContext(self.hwnd) orelse return;
        defer _ = ImmReleaseContext(self.hwnd, himc);
        var units: [256]u16 = undefined;
        const bytes = ImmGetCompositionStringW(himc, GCS_COMPSTR, &units, @sizeOf(@TypeOf(units)));
        if (bytes <= 0) {
            self.preedit_len = 0;
            self.preedit_cursor = -1;
            return;
        }
        const count: usize = @min(units.len, @as(usize, @intCast(bytes)) / 2);
        // a character index, or an error (negative)
        const caret = ImmGetCompositionStringW(himc, GCS_CURSORPOS, null, 0);
        self.preedit_len = compositionToUtf8(units[0..count], caret, &self.preedit_buf, &self.preedit_cursor);
        self.placeImeWindows();
    }

    fn onMouseMove(self: *Window, lp: LPARAM) void {
        if (!self.tracking_leave) {
            var tme = TRACKMOUSEEVENT{
                .cb = @sizeOf(TRACKMOUSEEVENT),
                .flags = TME_LEAVE,
                .hwnd = self.hwnd,
                .hover = 0,
            };
            if (TrackMouseEvent(&tme) != 0) self.tracking_leave = true;
        }
        const p = clientPoint(self.hwnd, lp);
        self.push(.{ .mouse_move = .{ .x = p.x, .y = p.y } });
    }

    fn onButton(self: *Window, button: MouseButton, pressed: bool, lp: LPARAM) void {
        // a frameless window holds the pointer from a press on its caption or border; let go
        if (button == .left and !pressed) _ = ReleaseCapture();
        const p = clientPoint(self.hwnd, lp);
        self.push(.{ .mouse_button = .{
            .button = button,
            .pressed = pressed,
            .mods = currentMods(),
            .x = p.x,
            .y = p.y,
        } });
    }

    fn onWheel(self: *Window, wp: WPARAM) void {
        const delta: i16 = @bitCast(@as(u16, @truncate(wp >> 16)));
        // Normalize to "notches" (one wheel click = 1.0), as other platforms report
        // it; the raw value is ±120 per notch and fcod treats it as notches.
        self.push(.{ .scroll = .{
            .x = 0,
            .y = @as(f32, @floatFromInt(delta)) / 120.0,
            .mods = currentMods(),
        } });
    }

    fn onChar(self: *Window, unit: u16) void {
        // A chord is not text: Ctrl+Space or Ctrl+Backspace also arrive as a character. Ctrl and
        // Alt together are AltGr, which does type (the Spanish @ is AltGr+2).
        const m = currentMods();
        if (m.ctrl != m.alt) return;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            self.pending_high_surrogate = unit;
            return;
        }
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            const hi = self.pending_high_surrogate;
            self.pending_high_surrogate = 0;
            if (hi == 0) return;
            const cp = 0x10000 + ((@as(u32, hi - 0xD800)) << 10) + (unit - 0xDC00);
            self.push(.{ .text = @intCast(cp) });
            return;
        }
        self.pending_high_surrogate = 0;
        self.push(.{ .text = @intCast(unit) });
    }
};

/// True when the current context's `GL_VERSION` is at least `maj.min`.
fn glVersionAtLeast(maj: u32, min: u32) bool {
    const s = glGetString(0x1F02) orelse return false;
    var it = std.mem.tokenizeAny(u8, std.mem.span(s), ". ");
    const M = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const m = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    return M > maj or (M == maj and m >= min);
}

fn clientPoint(hwnd: HWND, lp: LPARAM) struct { x: f32, y: f32 } {
    _ = hwnd;
    const u: usize = @bitCast(lp);
    const xw: i16 = @bitCast(@as(u16, @truncate(u)));
    const yw: i16 = @bitCast(@as(u16, @truncate(u >> 16)));
    return .{ .x = @floatFromInt(xw), .y = @floatFromInt(yw) };
}

fn currentMods() Mods {
    return .{
        .ctrl = GetKeyState(VK_CONTROL) < 0,
        .shift = GetKeyState(VK_SHIFT) < 0,
        .alt = GetKeyState(VK_MENU) < 0,
    };
}

fn vkToKey(vk: u32) ?Key {
    if (vk >= VK_A and vk <= VK_Z) return @fromBackingInt(@intCast(@backingInt(Key.a) + (vk - VK_A)));
    if (vk >= VK_0 and vk <= VK_9) return @fromBackingInt(@intCast(@backingInt(Key.n0) + (vk - VK_0)));
    if (vk >= VK_F1 and vk <= VK_F12) return @fromBackingInt(@intCast(@backingInt(Key.f1) + (vk - VK_F1)));
    return switch (vk) {
        VK_SPACE => .space,
        VK_ESCAPE => .escape,
        VK_RETURN => .enter,
        VK_TAB => .tab,
        VK_BACK => .backspace,
        VK_DELETE => .delete,
        VK_INSERT => .insert,
        VK_LEFT => .left,
        VK_RIGHT => .right,
        VK_UP => .up,
        VK_DOWN => .down,
        VK_HOME => .home,
        VK_END => .end,
        VK_PRIOR => .page_up,
        VK_NEXT => .page_down,
        VK_OEM_MINUS => .minus,
        VK_OEM_PLUS => .equal,
        VK_OEM_COMMA => .comma,
        0x10 => .shift, // VK_SHIFT
        0x11 => .ctrl, // VK_CONTROL
        0x12 => .alt, // VK_MENU
        0x5B, 0x5C => .super, // VK_LWIN, VK_RWIN
        VK_ADD => .kp_add,
        VK_SUBTRACT => .kp_subtract,
        else => .unknown,
    };
}

fn wndProc(hwnd: HWND, msg: UINT, wp: WPARAM, lp: LPARAM) callconv(.winapi) LRESULT {
    const raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    const self: ?*Window = if (raw == 0) null else @ptrFromInt(@as(usize, @bitCast(raw)));

    switch (msg) {
        WM_SIZE => {
            if (self) |w| {
                w.onSize();
                w.render();
            }
            return 0;
        },
        WM_ENTERSIZEMOVE => {
            if (self) |w| w.size_moving = true;
            return 0;
        },
        WM_EXITSIZEMOVE => {
            if (self) |w| {
                w.size_moving = false;
                w.updateClientSize();
                w.render(); // commit the settled size at once
            }
            return 0;
        },
        WM_PAINT => {
            if (self) |w| {
                var ps: PAINTSTRUCT = undefined;
                _ = BeginPaint(w.hwnd, &ps);
                w.refresh = true;
                w.render();
                _ = EndPaint(w.hwnd, &ps);
            }
            return 0;
        },
        WM_DPICHANGED => {
            if (self) |w| {
                // lParam points at the rectangle Windows suggests for the new scale: taking it
                // keeps the window the same physical size
                if (lp != 0) {
                    const r: *const RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                    // NOZORDER | NOACTIVATE
                    _ = SetWindowPos(
                        hwnd,
                        null,
                        r.left,
                        r.top,
                        r.right - r.left,
                        r.bottom - r.top,
                        0x0004 | 0x0010,
                    );
                }
                if (w.hdc) |h| w.dpi_scale = @as(f32, @floatFromInt(GetDeviceCaps(h, LOGPIXELSY))) / 96.0;
                w.updateClientSize();
            }
            return 0;
        },
        WM_SETTINGCHANGE => {
            // the user switched the system theme: lParam names the setting ("ImmersiveColorSet")
            if (lp != 0) {
                const name: [*:0]const u16 = @ptrFromInt(@as(usize, @bitCast(lp)));
                if (std.mem.eql(
                    u16,
                    std.mem.span(name),
                    std.unicode.utf8ToUtf16LeStringLiteral("ImmersiveColorSet"),
                )) applyThemeToFrame(hwnd);
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        },
        WM_ERASEBKGND => {
            // With a paint hook every resize draws the whole client: erasing first only flashes
            // black between frames
            if (self) |w| if (w.frame_cb != null) return 1;
            return DefWindowProcW(hwnd, msg, wp, lp); // erase with the black brush
        },
        WM_KEYDOWN, WM_SYSKEYDOWN => {
            // Alt+F4 is the system's own close (the default handler turns it into WM_CLOSE)
            if (msg == WM_SYSKEYDOWN and wp == VK_F4) return DefWindowProcW(hwnd, msg, wp, lp);
            if (self) |w| w.onKey(@truncate(wp), false);
            return 0;
        },
        WM_KEYUP, WM_SYSKEYUP => {
            if (self) |w| w.onKey(@truncate(wp), true);
            return 0;
        },
        WM_CHAR, WM_SYSCHAR => {
            if (self) |w| w.onChar(@truncate(wp));
            return 0;
        },
        WM_MOUSEMOVE => {
            if (self) |w| w.onMouseMove(lp);
            return 0;
        },
        WM_IME_STARTCOMPOSITION => {
            // the app draws the composition itself, at its caret: not passing this on keeps the
            // system's own composition window away
            if (self) |w| w.placeImeWindows();
            return 0;
        },
        WM_IME_COMPOSITION => {
            const flags: u32 = @truncate(@as(usize, @bitCast(lp)));
            if (self) |w| {
                if (flags & GCS_COMPSTR != 0) w.readComposition();
                if (flags & GCS_RESULTSTR != 0) {
                    // committed: the text arrives as ordinary WM_CHAR through the default
                    // handling below
                    w.preedit_len = 0;
                    w.preedit_cursor = -1;
                }
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        },
        WM_IME_ENDCOMPOSITION => {
            if (self) |w| {
                w.preedit_len = 0;
                w.preedit_cursor = -1;
            }
            return 0;
        },
        WM_SETCURSOR => {
            // in the client area (the frame's caption and buttons pass here as client too) this
            // window's own cursor; elsewhere the system's
            if ((@as(usize, @bitCast(lp)) & 0xffff) == HTCLIENT) if (self) |w| if (w.cursor) |c| {
                _ = SetCursor(c);
                return 1;
            };
            return DefWindowProcW(hwnd, msg, wp, lp);
        },
        WM_MOUSELEAVE => {
            // without this a window keeps showing hover where the pointer left it
            if (self) |w| {
                w.tracking_leave = false;
                w.push(.mouse_leave);
            }
            return 0;
        },
        WM_LBUTTONDOWN, WM_LBUTTONUP => {
            if (self) |w| w.onButton(.left, msg == WM_LBUTTONDOWN, lp);
            return 0;
        },
        WM_RBUTTONDOWN, WM_RBUTTONUP => {
            if (self) |w| w.onButton(.right, msg == WM_RBUTTONDOWN, lp);
            return 0;
        },
        WM_MBUTTONDOWN, WM_MBUTTONUP => {
            if (self) |w| w.onButton(.middle, msg == WM_MBUTTONDOWN, lp);
            return 0;
        },
        WM_MOUSEWHEEL => {
            if (self) |w| w.onWheel(wp);
            return 0;
        },
        WM_CLOSE => {
            // only this window is asked to close: the engine decides what that means (the main
            // one ends the run). A WM_QUIT here would end every window of the process, including
            // the ones that are staying.
            if (self) |w| w.push(.{ .close = {} });
            return 0;
        },
        else => {},
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

test "a composition string becomes UTF-8, with the caret in bytes, whole surrogate pairs and a cut" {
    var out: [64]u8 = undefined;
    var caret: i32 = 0;
    // "に" "ほ" (3 bytes each), caret after the first
    const jp = [_]u16{ 0x306B, 0x307B };
    var n = compositionToUtf8(&jp, 1, &out, &caret);
    try std.testing.expectEqualStrings("\u{306b}\u{307b}", out[0..n]);
    try std.testing.expectEqual(@as(i32, 3), caret);
    // the caret at the end, and none at all
    n = compositionToUtf8(&jp, 2, &out, &caret);
    try std.testing.expectEqual(@as(i32, 6), caret);
    n = compositionToUtf8(&jp, -1, &out, &caret);
    try std.testing.expectEqual(@as(i32, -1), caret);
    // U+1F600 is a surrogate pair in UTF-16 and four bytes in UTF-8; a lone surrogate is the
    // replacement character
    const emoji = [_]u16{ 'a', 0xD83D, 0xDE00, 0xD800 };
    n = compositionToUtf8(&emoji, 1, &out, &caret);
    try std.testing.expectEqualStrings("a\u{1F600}\u{FFFD}", out[0..n]);
    try std.testing.expectEqual(@as(i32, 1), caret);
    // a buffer too small for the last character stops before it, never inside it
    var small: [4]u8 = undefined;
    n = compositionToUtf8(&jp, -1, &small, &caret);
    try std.testing.expectEqualStrings("\u{306b}", small[0..n]);
}
