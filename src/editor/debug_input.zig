//! The input of a program being debugged: a named pipe the editor makes, that the adapter is told to give the program as its standard
//! input (`launch.zon`'s `.input = true`). A debug adapter has no request for typing to a program, and `lldb-dap` has this setting.
//! Linux only. The editor holds both ends open, so opening never blocks and the program sees no end of input while the session lasts.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const supported = builtin.os.tag == .linux;

pub const Error = error{ Unsupported, CannotCreate, WouldBlock, WriteFailed };

const prefix = "/tmp/lcod-input-";
const name = "/in";
const random_bytes = 8;
const dir_len = prefix.len + random_bytes * 2;

pub const Input = struct {
    fd: i32,
    /// `<prefix><random>/in` and its NUL. No spaces or quotes: it goes into an adapter's command line.
    buffer: [dir_len + name.len + 1]u8,

    pub fn path(in: *const Input) []const u8 {
        return in.buffer[0 .. dir_len + name.len];
    }

    fn pathZ(in: *const Input) [*:0]const u8 {
        return @ptrCast(&in.buffer);
    }

    /// A new pipe in a folder of its own that only this user can enter.
    pub fn create(io: std.Io) Error!Input {
        if (!supported) return error.Unsupported;
        var random: [random_bytes]u8 = undefined;
        io.random(&random);
        var in: Input = .{ .fd = -1, .buffer = undefined };
        _ = std.fmt.bufPrint(&in.buffer, "{s}{s}{s}\x00", .{ prefix, std.fmt.bytesToHex(random, .lower), name }) catch unreachable;

        var dir: [dir_len + 1]u8 = undefined;
        @memcpy(dir[0..dir_len], in.buffer[0..dir_len]);
        dir[dir_len] = 0;
        const dir_z: [*:0]const u8 = @ptrCast(&dir);
        // `mkdir` fails when the name is taken, so nobody else's folder is used.
        if (linux.errno(linux.mkdir(dir_z, 0o700)) != .SUCCESS) return error.CannotCreate;
        errdefer _ = linux.rmdir(dir_z);
        if (linux.errno(linux.mknod(in.pathZ(), linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return error.CannotCreate;
        errdefer _ = linux.unlink(in.pathZ());
        const rc = linux.open(in.pathZ(), .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.CannotCreate;
        in.fd = @intCast(rc);
        return in;
    }

    /// Writes all of `bytes` or says why not; never blocks. A write no longer than the system's `PIPE_BUF` (4096) goes whole or not at all.
    pub fn write(in: *const Input, bytes: []const u8) Error!void {
        if (!supported) return error.Unsupported;
        const rc = linux.write(in.fd, bytes.ptr, bytes.len);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc != bytes.len) return error.WouldBlock,
            .AGAIN => return error.WouldBlock,
            else => return error.WriteFailed,
        }
    }

    /// Closes the pipe and removes it and its folder.
    pub fn deinit(in: *Input) void {
        if (!supported) return;
        _ = linux.close(in.fd);
        _ = linux.unlink(in.pathZ());
        var dir = in.buffer;
        dir[dir_len] = 0;
        _ = linux.rmdir(@ptrCast(&dir));
    }
};
