const std = @import("std");

pub fn read(io: std.Io, arena: std.mem.Allocator, limit: usize) ![]u8 {
    var buf: [4096]u8 = undefined;
    var r = std.Io.File.stdin().readerStreaming(io, &buf);
    return r.interface.allocRemaining(arena, .limited(limit));
}
