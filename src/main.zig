const std = @import("std");
const kann_was = @import("kann_was");

pub fn main(init: std.process.Init) !void {
    var buffer: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    try stdout.interface.print("{s}\n", .{kann_was.name});
    try stdout.interface.flush();
}
