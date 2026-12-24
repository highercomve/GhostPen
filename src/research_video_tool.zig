//! Research's video mode: running a helper program (yt-dlp, ffmpeg,
//! ffprobe) to its end or to a limit, and finding one on this computer.
//!
//! A helper runs in its own process group with no stdin, its output read
//! line by line and bounded. A watchdog ends it (and what it started) when
//! the import is cancelled, it runs too long or its folder grows past its
//! budget. It is started through the child guard (src/child_guard.zig), so
//! it also ends if GhostPen itself dies.

const std = @import("std");
const oriel = @import("oriel");
const builtin = @import("builtin");
const ProcessTree = @import("process_tree.zig");

pub const Stop = enum(u8) { none, cancelled, timeout, disk };

pub const RunLimits = struct {
    timeout_ms: u64,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// A folder whose whole content (subfolders too) is bounded while the
    /// tool runs and checked once more when it ends.
    watch_dir: ?[]const u8 = null,
    max_dir_bytes: u64 = 0,
    stdout_limit: usize = 4 * 1024 * 1024,
    /// The tool prints bytes, not lines of text.
    raw_stdout: bool = false,
    /// Where the tool runs; null = where GhostPen does.
    cwd: ?[]const u8 = null,
};

pub const LineSink = struct {
    ctx: *anyopaque,
    lineFn: *const fn (ctx: *anyopaque, line: []const u8) void,
};

pub const RunResult = struct {
    ok: bool,
    stop: Stop,
    stdout: []const u8,
    /// The last 64 KB of stderr.
    stderr: []const u8,
};

/// One pipe of a child, read line by line: kept (bounded) and passed on.
const Stream = struct {
    io: std.Io,
    file: std.Io.File,
    limit: usize,
    /// Over the limit: drop the oldest half (stderr) or the newest lines.
    keep_tail: bool,
    lines: ?LineSink,
    lines_mutex: *std.Io.Mutex,
    /// Bytes, not lines: kept as they come, up to the limit.
    raw: bool = false,
    out: std.ArrayList(u8) = .empty,

    const gpa = oriel.gpa;

    fn pump(s: *Stream) void {
        var buf: [16 * 1024]u8 = undefined;
        var r = s.file.readerStreaming(s.io, &buf);
        // Bounded by the child's life: the watchdog ends it.
        var chunk: [1024]u8 = undefined;
        while (s.raw) {
            const n = r.interface.readSliceShort(&chunk) catch return;
            if (n == 0) return;
            s.out.appendSlice(gpa, chunk[0..@min(n, s.limit - s.out.items.len)]) catch return;
        }
        while (true) {
            const line = r.interface.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    _ = r.interface.discardDelimiterInclusive('\n') catch return;
                    continue;
                },
                error.ReadFailed => return,
            } orelse return;
            s.add(std.mem.trimEnd(u8, line, "\r"));
        }
    }

    fn add(s: *Stream, line: []const u8) void {
        if (s.lines) |sink| {
            s.lines_mutex.lockUncancelable(s.io);
            defer s.lines_mutex.unlock(s.io);
            sink.lineFn(sink.ctx, line);
        }
        if (line.len + 1 > s.limit) return;
        if (s.out.items.len + line.len + 1 > s.limit) {
            if (!s.keep_tail) return;
            const drop = @max(s.out.items.len / 2, line.len + 1);
            const keep = s.out.items.len - @min(drop, s.out.items.len);
            std.mem.copyForwards(u8, s.out.items[0..keep], s.out.items[s.out.items.len - keep ..]);
            s.out.items.len = keep;
        }
        s.out.appendSlice(gpa, line) catch return;
        s.out.append(gpa, '\n') catch return;
    }
};

/// Ends a tool that was cancelled, ran too long or filled its folder.
const Watch = struct {
    io: std.Io,
    tree: ProcessTree.Stop,
    limits: RunLimits,
    done: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(Stop) = .init(.none),

    fn run(w: *Watch) void {
        const began = std.Io.Clock.awake.now(w.io);
        var unread: u8 = 0;
        // Bounded by the deadline: it ends the loop at the latest.
        while (!w.done.load(.acquire)) {
            w.io.sleep(.fromMilliseconds(100), .awake) catch {};
            const elapsed = began.durationTo(std.Io.Clock.awake.now(w.io)).toMilliseconds();
            // A folder that can't be measured three times running isn't
            // within its budget: the tool stops.
            const full = if (w.limits.watch_dir) |dir| blk: {
                const used = dirBytes(w.io, dir);
                unread = if (used == null) unread + 1 else 0;
                break :blk unread >= 3 or (used orelse 0) > w.limits.max_dir_bytes;
            } else false;
            const why: Stop = if (w.limits.cancel != null and w.limits.cancel.?.load(.acquire))
                .cancelled
            else if (elapsed > w.limits.timeout_ms)
                .timeout
            else if (full)
                .disk
            else
                .none;
            if (why == .none) continue;
            if (w.done.load(.acquire)) return;
            w.stop.store(why, .release);
            w.tree.stop();
            return;
        }
    }
};

/// The total size of the files in `path` and its subfolders; null when it
/// can't be read (or is deeper or fuller than a job folder ever is).
fn dirBytes(io: std.Io, path: []const u8) ?u64 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var budget: usize = 20_000;
    return treeBytes(io, dir, 0, &budget);
}

fn treeBytes(io: std.Io, dir: std.Io.Dir, depth: u8, budget: *usize) ?u64 {
    if (depth > 6) return null;
    var it = dir.iterate();
    var total: u64 = 0;
    // Bounded by `budget`: the entries looked at in the whole tree.
    while (true) {
        if (budget.* == 0) return null;
        budget.* -= 1;
        const entry = (it.next(io) catch return null) orelse break;
        switch (entry.kind) {
            // A file renamed or deleted since it was listed counts for nothing.
            .file => total += (dir.statFile(io, entry.name, .{}) catch continue).size,
            .directory => {
                var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer sub.close(io);
                total += treeBytes(io, sub, depth + 1, budget) orelse return null;
            },
            else => {},
        }
    }
    return total;
}

/// Run `argv` to its end (or to a limit) with no stdin. `env` replaces the
/// environment when given. Results are copied into `arena`.
pub fn runTool(
    io: std.Io,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    env: ?*const std.process.Environ.Map,
    limits: RunLimits,
    lines: ?LineSink,
) error{ OutOfMemory, SpawnFailed }!RunResult {
    std.debug.assert(argv.len > 0 and limits.timeout_ms > 0);
    var tree = ProcessTree.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
        .cwd = if (limits.cwd) |dir| .{ .path = dir } else .inherit,
    }) catch return error.SpawnFailed;
    defer tree.deinit(io);
    const child = &tree.child;
    var watch: Watch = .{ .io = io, .tree = tree.stop_handle, .limits = limits };
    var lines_mutex: std.Io.Mutex = .init;
    var out: Stream = .{ .io = io, .file = child.stdout.?, .limit = limits.stdout_limit, .raw = limits.raw_stdout, .keep_tail = false, .lines = lines, .lines_mutex = &lines_mutex };
    var err: Stream = .{ .io = io, .file = child.stderr.?, .limit = 64 * 1024, .keep_tail = true, .lines = lines, .lines_mutex = &lines_mutex };
    defer out.out.deinit(Stream.gpa);
    defer err.out.deinit(Stream.gpa);
    const watchdog = std.Thread.spawn(.{}, Watch.run, .{&watch}) catch {
        tree.stop();
        return error.SpawnFailed;
    };
    const err_thread = std.Thread.spawn(.{}, Stream.pump, .{&err}) catch {
        tree.stop();
        watch.done.store(true, .release);
        watchdog.join();
        return error.SpawnFailed;
    };
    out.pump();
    err_thread.join();
    watch.done.store(true, .release);
    watchdog.join();
    // On POSIX the supervisor retains the output descriptors until it
    // exits. Bound the wait even when stdio was closed independently.
    const term = tree.wait(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(@min(limits.timeout_ms, std.math.maxInt(i64)))) } }) catch std.process.Child.Term{ .unknown = 0 };
    var stop = watch.stop.load(.acquire);
    // A tool that ended between two looks at its folder is measured here.
    if (stop == .none) if (limits.watch_dir) |dir| {
        if ((dirBytes(io, dir) orelse std.math.maxInt(u64)) > limits.max_dir_bytes) stop = .disk;
    };
    return .{
        .ok = stop == .none and term == .exited and term.exited == 0,
        .stop = stop,
        .stdout = try arena.dupe(u8, out.out.items),
        .stderr = try arena.dupe(u8, err.out.items),
    };
}

/// The last line of what a helper printed, for the log.
pub fn lastLine(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    return if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| t[i + 1 ..] else t;
}

// ---- finding a program -----------------------------------------------------------------

pub const exe_suffix = if (builtin.os.tag == .windows) ".exe" else "";

pub fn isProgram(io: std.Io, path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (builtin.os.tag == .windows) return true;
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// `name` in the absolute folders of PATH (never the current folder).
pub fn findOnPath(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, comptime name: []const u8) error{OutOfMemory}!?[]const u8 {
    const path_var = env.get("PATH") orelse return null;
    var it = std.mem.tokenizeScalar(u8, path_var, std.fs.path.delimiter);
    var n: usize = 0;
    while (it.next()) |dir| : (n += 1) {
        if (n >= 256) break;
        const candidate = try std.fs.path.join(arena, &.{ dir, name ++ exe_suffix });
        if (isProgram(io, candidate)) return candidate;
    }
    return null;
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "runTool: the output, the exit and a deadline" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const said = try runTool(testing.io, a, &.{ "/bin/sh", "-c", "echo out; echo err >&2" }, null, .{ .timeout_ms = 10_000 }, null);
    try testing.expect(said.ok);
    try testing.expectEqualStrings("out\n", said.stdout);
    try testing.expectEqualStrings("err", lastLine(said.stderr));
    const failed = try runTool(testing.io, a, &.{ "/bin/sh", "-c", "exit 3" }, null, .{ .timeout_ms = 10_000 }, null);
    try testing.expect(!failed.ok and failed.stop == .none);
    const slow = try runTool(testing.io, a, &.{ "/bin/sh", "-c", "sleep 30" }, null, .{ .timeout_ms = 200 }, null);
    try testing.expect(!slow.ok);
    try testing.expectEqual(Stop.timeout, slow.stop);
}
