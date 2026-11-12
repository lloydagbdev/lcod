const std = @import("std");
const Io = std.Io;

const gris = @import("gris");

pub fn main(init: std.process.Init) !void {
    var buffer: [1024]u8 = undefined;
    var file_writer: Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &file_writer.interface;

    try out.print("{s}\n", .{gris.name});
    try out.flush();
}
