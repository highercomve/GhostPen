//! Report a failed model download through the Settings window and IPC.
const std = @import("std");
const oriel = @import("oriel");
const llm_models = @import("llm_models.zig");
const events = @import("app_events.zig").events;
const windows = @import("app_windows.zig");

pub const Kind = enum { llm, whisper };

pub fn Emitter(comptime kind: Kind) type {
    return struct {
        pub fn progress(_: void, update: llm_models.Progress) void {
            const label = windows.windowFor("settings");
            switch (kind) {
                .llm => events.emitTo(label, .@"ghostpen://llm-download", update) catch {},
                .whisper => events.emitTo(label, .@"ghostpen://whisper-download", update) catch {},
            }
        }
    };
}

fn reportError(arena: std.mem.Allocator, id: []const u8, status: std.http.Status, err: anyerror, comptime emit: fn (void, llm_models.Progress) void) !void {
    // Another download is already running, so keep its progress visible.
    if (err == error.Busy) return oriel.ipc.fail("Another model is downloading.", .{});
    const message = try llm_models.downloadErrorMessage(arena, err, status);
    emit({}, .{ .id = id, .state = if (err == error.Cancelled) "cancelled" else "error", .message = message });
    if (err == error.Cancelled) return;
    return oriel.ipc.fail("{s}", .{message});
}

pub fn finish(arena: std.mem.Allocator, id: []const u8, status: std.http.Status, result: anytype, comptime emit: fn (void, llm_models.Progress) void) !void {
    _ = result catch |err| return reportError(arena, id, status, err, emit);
    emit({}, .{ .id = id, .state = "done" });
}
