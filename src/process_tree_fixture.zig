//! Standalone entry point for real-process tests without GUI startup.
const std = @import("std");
const guard = @import("child_guard.zig");
const ProcessTree = @import("process_tree.zig");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return 125;
    if (std.mem.eql(u8, args[1], guard.flag)) {
        const words = try arena.alloc([]const u8, args.len - 2);
        for (words, args[2..]) |*word, arg| word.* = arg;
        return guard.main(init.io, words);
    }
    if (!std.mem.eql(u8, args[1], "--test-parent") or args.len != 3) return 125;
    guard.exe = try std.process.executablePathAlloc(init.io, arena);
    var tree = try ProcessTree.spawn(init.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 60 & echo \"$$ $!\" > \"$1\"; wait", "worker", args[2] },
    });
    defer tree.deinit(init.io);
    _ = try tree.wait(init.io, .none);
    return 0;
}
