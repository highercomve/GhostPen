//! Timeout and cancellation polling for a request raced with std.Io.Select.
const std = @import("std");

pub fn Wait(comptime Cancellation: type, comptime isCancelled: fn (Cancellation) bool) type {
    return struct {
        pub fn run(io: std.Io, ms: u32, cancellation: ?Cancellation) bool {
            const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + ms;
            while (true) {
                if (cancellation) |ticket| if (isCancelled(ticket)) return true;
                const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
                if (remaining <= 0) return false;
                io.sleep(.fromMilliseconds(if (cancellation == null) remaining else @min(remaining, 50)), .awake) catch return false;
            }
        }
    };
}
