//! Piped child setup shared by the local chat and transcription clients.
const std = @import("std");
const ProcessTree = @import("process_tree.zig");

pub fn spawn(io: std.Io, argv: []const []const u8) !ProcessTree {
    return ProcessTree.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
}

fn State(comptime Runner: type) type {
    return struct { runner: *Runner, buffer: []u8 };
}

/// Allocate the runner and its line buffer, closing the child on failure.
pub fn allocate(comptime Runner: type, io: std.Io, gpa: std.mem.Allocator, child: *ProcessTree, capacity: usize) std.mem.Allocator.Error!State(Runner) {
    errdefer child.deinit(io);
    const runner = try gpa.create(Runner);
    errdefer gpa.destroy(runner);
    return .{ .runner = runner, .buffer = try gpa.alloc(u8, capacity) };
}
