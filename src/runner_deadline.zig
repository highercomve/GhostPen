//! Local model request cancellation and process deadlines.
const std = @import("std");
const ProcessTree = @import("process_tree.zig");

pub const Deadline = struct {
    child: *ProcessTree,
    cancellation: ?Cancellation = null,
    kill_after_ms: u64,
    stop_on: ?*const std.atomic.Value(bool) = null,
    done: std.Io.Event = .unset,
    io: std.Io = undefined,
    timed_out: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const Cancellation = struct { after_ms: u64, callback: *const fn (std.Io) void };

    pub fn start(self: *Deadline, io: std.Io) void {
        self.io = io;
        self.thread = std.Thread.spawn(.{}, run, .{ self, io }) catch null;
    }

    /// Stop watching (idempotent).
    pub fn finish(self: *Deadline) void {
        self.done.set(self.io);
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn run(self: *Deadline, io: std.Io) void {
        var waited: u64 = 0;
        var cancelled = false;
        while (!self.done.isSet()) : (waited += 50) {
            if (self.stop_on) |flag| if (flag.load(.acquire)) {
                self.child.stop();
                return;
            };
            if (self.cancellation) |cancellation| if (!cancelled and waited >= cancellation.after_ms) {
                cancelled = true;
                self.timed_out.store(true, .release);
                cancellation.callback(io);
            };
            if (waited >= self.kill_after_ms) {
                self.timed_out.store(true, .release);
                self.child.stop();
                return;
            }
            self.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(50) } }) catch continue;
        }
    }
};
