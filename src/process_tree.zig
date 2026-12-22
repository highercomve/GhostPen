//! Owned command tree. Only the owner reaps it or closes the pipes.
//! Watchdogs borrow its Stop handle and finish before the owner reaps.
const std = @import("std");
const builtin = @import("builtin");
const guard = @import("child_guard.zig");

const ProcessTree = @This();

child: std.process.Child,
stop_handle: Stop,

pub const Stop = struct {
    id: std.process.Child.Id,

    pub fn stop(self: Stop) void {
        if (builtin.os.tag == .windows) {
            _ = std.os.windows.ntdll.NtTerminateProcess(self.id, @enumFromInt(1));
        } else {
            std.posix.kill(self.id, .TERM) catch {};
        }
    }
};

pub fn spawn(io: std.Io, options: std.process.SpawnOptions) (std.process.SpawnError || error{GuardUnavailable})!ProcessTree {
    std.debug.assert(options.argv.len > 0);
    var wrapped = options;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const exe = guard.exe orelse if (builtin.is_test)
        std.Io.Dir.cwd().realPathFileAlloc(io, @import("process_tree_fixture").exe, arena) catch return error.GuardUnavailable
    else
        return error.GuardUnavailable;
    const parent = try std.fmt.allocPrint(arena, "{d}", .{guard.parentId()});
    wrapped.argv = try std.mem.concat(arena, []const u8, &.{ &.{ exe, guard.flag, parent, "--" }, options.argv });
    if (builtin.os.tag != .windows) wrapped.pgid = 0;
    const child = try std.process.spawn(io, wrapped);
    return .{ .child = child, .stop_handle = .{ .id = child.id.? } };
}

pub fn stop(self: *const ProcessTree) void {
    if (self.child.id != null) self.stop_handle.stop();
}

pub fn wait(self: *ProcessTree, io: std.Io, timeout: std.Io.Timeout) !std.process.Child.Term {
    if (timeout != .none) {
        const deadline = timeout.toDeadline(io);
        while (!guard.hasExited(self.child.id.?)) {
            if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) {
                self.stop();
                return error.Timeout;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
    return self.child.wait(io);
}

pub fn deinit(self: *ProcessTree, io: std.Io) void {
    if (self.child.id == null) return;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    self.stop();
    _ = self.child.wait(io) catch return;
}

/// Collect bounded output from a command and clean up on all error paths.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) !std.process.RunResult {
    var tree = try spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .create_no_window = options.create_no_window,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer tree.deinit(io);
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var readers: std.Io.File.MultiReader = undefined;
    readers.init(gpa, io, buffer.toStreams(), &.{ tree.child.stdout.?, tree.child.stderr.? });
    defer readers.deinit();
    const deadline = options.timeout.toDeadline(io);
    while (readers.fill(options.reserve_amount, deadline)) |_| {
        if (options.stdout_limit.toInt()) |limit| if (readers.reader(0).buffered().len > limit) return error.StreamTooLong;
        if (options.stderr_limit.toInt()) |limit| if (readers.reader(1).buffered().len > limit) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try readers.checkAnyError();
    const term = try tree.wait(io, deadline);
    const stdout = try readers.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = try readers.toOwnedSlice(1) };
}

const testing = std.testing;
const test_timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };

fn readTestPids(dir: std.Io.Dir, file: []const u8) ![2]std.posix.pid_t {
    for (0..100) |_| {
        var buf: [80]u8 = undefined;
        if (dir.readFile(testing.io, file, &buf)) |data| {
            if (std.mem.endsWith(u8, data, "\n")) {
                var words = std.mem.tokenizeAny(u8, data, " \n");
                const leader = try std.fmt.parseInt(std.posix.pid_t, words.next() orelse return error.MissingLeader, 10);
                const grandchild = try std.fmt.parseInt(std.posix.pid_t, words.next() orelse return error.MissingGrandchild, 10);
                try testing.expect(leader > 1 and grandchild > 1);
                return .{ leader, grandchild };
            }
        } else |_| {}
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestProcessDidNotStart;
}

fn procExists(pid: std.posix.pid_t) bool {
    var buf: [48]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/proc/{d}", .{pid}) catch unreachable;
    std.Io.Dir.cwd().access(testing.io, path, .{}) catch |err| return err != error.FileNotFound;
    return true;
}

fn expectGone(pids: [2]std.posix.pid_t) !void {
    for (0..195) |_| {
        if (!procExists(pids[0]) and !procExists(pids[1])) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestProcessSurvived;
}

test "parent SIGKILL removes the helper and its grandchild" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const pid_file = try std.fs.path.join(testing.allocator, &.{ dir, "pids" });
    defer testing.allocator.free(pid_file);
    // Start a parent outside the tree API so SIGKILL simulates GhostPen's death.
    var parent = try std.process.spawn(testing.io, .{
        .argv = &.{ @import("process_tree_fixture").exe, "--test-parent", pid_file },
    });
    defer parent.kill(testing.io);
    const pids = try readTestPids(tmp.dir, "pids");
    parent.kill(testing.io);
    try expectGone(pids);
}

test "Stop escalates for a TERM-resistant tree and leaves a separate tree running" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const script = "trap '' TERM; sleep 60 & echo \"$$ $!\" > \"$1\"; wait";
    var first = try spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", script, "worker", "first" }, .cwd = .{ .path = dir } });
    defer first.deinit(testing.io);
    var second = try spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", script, "worker", "second" }, .cwd = .{ .path = dir } });
    defer second.deinit(testing.io);
    const victims = try readTestPids(tmp.dir, "first");
    const others = try readTestPids(tmp.dir, "second");
    const began = std.Io.Clock.awake.now(testing.io);
    first.stop();
    const term = try first.wait(testing.io, test_timeout);
    try testing.expectEqual(@as(u8, 137), term.exited);
    const elapsed = began.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds();
    try testing.expect(elapsed >= 850 and elapsed < 2000);
    try testing.expect(!procExists(victims[0]) and !procExists(victims[1]));
    try testing.expect(procExists(others[0]) and procExists(others[1]));
}

test "the guard relays the command exit status" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tree = try spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exit 47" } });
    defer tree.deinit(testing.io);
    const term = try tree.wait(testing.io, test_timeout);
    try testing.expectEqual(@as(u8, 47), term.exited);
}

test "Research video cancel stops a running ffmpeg stub and its descendant" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const tool = @import("research_video_tool.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "ffmpeg",
        .data = "#!/bin/sh\nsleep 60 & echo \"$$ $!\" > pids; wait\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const ffmpeg = try std.fs.path.join(arena, &.{ dir, "ffmpeg" });
    const Cancel = struct {
        ready: ?[2]std.posix.pid_t = null,
        flag: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), temp: std.Io.Dir) void {
            self.ready = readTestPids(temp, "pids") catch null;
            self.flag.store(true, .release);
        }
    };
    var cancel: Cancel = .{};
    const button = try std.Thread.spawn(.{}, Cancel.run, .{ &cancel, tmp.dir });
    const result = tool.runTool(testing.io, arena, &.{ffmpeg}, null, .{ .timeout_ms = 1900, .cwd = dir, .cancel = &cancel.flag }, null);
    button.join();
    try testing.expectEqual(tool.Stop.cancelled, (try result).stop);
    const pids = cancel.ready orelse return error.TestProcessDidNotStart;
    try testing.expect(!procExists(pids[0]) and !procExists(pids[1]));
}

test "an invalid guard invocation is refused" {
    try testing.expectEqual(@as(u8, 125), guard.main(testing.io, &.{ "not-a-pid", "--", "ignored" }));
    try testing.expectEqual(@as(u8, 125), guard.main(testing.io, &.{ "2", "--" }));
}

test "a missing parent prevents the command from starting" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var supervisor = try std.process.spawn(testing.io, .{
        .argv = &.{ @import("process_tree_fixture").exe, guard.flag, "2147483647", "--", "/bin/sh", "-c", "exit 1" },
    });
    defer supervisor.kill(testing.io);
    for (0..100) |_| {
        if (guard.hasExited(supervisor.id.?)) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestGuardDidNotExit;
    const term = try supervisor.wait(testing.io);
    try testing.expectEqual(@as(u8, 126), term.exited);
}

test "the Linux subreaper stops a descendant that created its own session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    std.Io.Dir.cwd().access(testing.io, "/usr/bin/setsid", .{ .execute = true }) catch return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const script = "/usr/bin/setsid /bin/sh -c 'echo \"$1 $$\" > pids; exec sleep 60' worker \"$$\" & wait";
    var tree = try spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", script }, .cwd = .{ .path = dir } });
    defer tree.deinit(testing.io);
    const victims = try readTestPids(tmp.dir, "pids");
    tree.stop();
    _ = try tree.wait(testing.io, test_timeout);
    try testing.expect(!procExists(victims[0]) and !procExists(victims[1]));
}
