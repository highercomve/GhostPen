//! Bounded JSON POSTs to the local embedding service.
const std = @import("std");
const http_timeout = @import("http_timeout.zig");

const Answer = struct { status: std.http.Status, body: []const u8 };

/// The most of one answer read: a batch of 768-float vectors as JSON is a
/// few MiB; more is a broken or hostile service.
const max_answer_bytes = 64 * 1024 * 1024;

/// One POST: where to, the JSON body, and the time and size its answer gets.
const Post = struct {
    url: []const u8,
    payload: []u8,
    timeout_ms: u32,
    answer_limit: usize = max_answer_bytes,
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// POST JSON and read the whole answer within the time and size limits.
pub fn post(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, what: Post) !Answer {
    const Fetch = struct {
        fn run(i: std.Io, alloc: std.mem.Allocator, result_alloc: std.mem.Allocator, u: []const u8, body: []u8, limit: usize) anyerror!Answer {
            var client: std.http.Client = .{ .allocator = alloc, .io = i };
            defer client.deinit();
            var request = try client.request(.POST, try std.Uri.parse(u), .{
                .redirect_behavior = .unhandled,
                .keep_alive = false,
                .headers = .{
                    .accept_encoding = .{ .override = "identity" },
                    .content_type = .{ .override = "application/json" },
                },
            });
            defer request.deinit();
            try request.sendBodyComplete(body);
            var response = try request.receiveHead(&.{});
            if (response.head.content_encoding != .identity) return error.UnsupportedCompressionMethod;
            const status = response.head.status;
            var transfer_buffer: [64]u8 = undefined;
            const reader = response.reader(&transfer_buffer);
            return .{ .status = status, .body = try reader.allocRemaining(result_alloc, .limited(limit)) };
        }
    };
    const Outcome = union(enum) { done: anyerror!Answer, timeout: bool };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);
    try sel.concurrent(.done, Fetch.run, .{ io, gpa, arena, what.url, what.payload, what.answer_limit });
    defer sel.cancelDiscard();
    // The fetch points into this frame: never return while it may still run.
    try sel.concurrent(.timeout, http_timeout.Wait(*const std.atomic.Value(bool), isCancelled).run, .{ io, what.timeout_ms, what.cancel });
    return switch (try sel.await()) {
        .timeout => |cancelled| if (cancelled) error.IndexStopped else error.EmbeddingTimeout,
        .done => |result| result,
    };
}

fn isCancelled(flag: *const std.atomic.Value(bool)) bool {
    return flag.load(.acquire);
}
