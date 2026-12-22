//! The HTTP server for replaying meeting audio.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const services = @import("app_services.zig");
const gpa = std.heap.smp_allocator;
const log = std.log.scoped(.meetings);

// ---- the Meetings window's audio -------------------------------------------------------------

/// WebKitGTK's <audio> can't read app:// URLs: the recordings are served
/// over 127.0.0.1 (oriel.media_server, range requests) while the Meetings
/// window wants them.
var media_mutex: std.Io.Mutex = .init;
/// The HTTP media server (desktop); Android plays them through oriel.media_scheme.
const has_media = oriel.media_server.available;
var media: if (has_media) ?*oriel.media_server.Server else ?*anyopaque = null;
var media_root: []u8 = &.{};

const media_ports = [_]u16{ 8791, 8792, 8793, 8794, 8795, 8796, 8797, 8798, 8799 };

/// The base URL of the running media server (started on first use).
pub fn baseUrl(arena: std.mem.Allocator, root: []const u8) ![]const u8 {
    // Android: the WebView streams them from the app's own origin (oriel.media_scheme).
    if (comptime builtin.abi.isAndroid()) {
        try oriel.media_scheme.setRoot(root, .inside_root);
        return std.mem.trimEnd(u8, oriel.media_scheme.base_url, "/");
    }
    if (!has_media) return error.Unsupported;
    media_mutex.lockUncancelable(services.io());
    defer media_mutex.unlock(services.io());
    if (media) |srv| {
        if (std.mem.eql(u8, media_root, root)) return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{srv.port});
        stopMediaLocked();
    }
    std.Io.Dir.cwd().createDirPath(services.io(), root) catch {};
    const srv = try gpa.create(oriel.media_server.Server);
    errdefer gpa.destroy(srv);
    const owned_root = try gpa.dupe(u8, root);
    errdefer gpa.free(owned_root);
    var last: anyerror = error.AddressInUse;
    for (media_ports) |port| {
        srv.start(services.io(), gpa, .{ .root_dir = owned_root, .port = port }) catch |err| {
            last = err;
            continue;
        };
        media = srv;
        media_root = owned_root;
        log.info("meetings: audio served on 127.0.0.1:{d}", .{port});
        return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port});
    }
    return last;
}

fn stopMediaLocked() void {
    if (!has_media) return;
    const srv = media orelse return;
    srv.stop();
    gpa.destroy(srv);
    gpa.free(media_root);
    media = null;
    media_root = &.{};
}

pub fn stop() void {
    media_mutex.lockUncancelable(services.io());
    defer media_mutex.unlock(services.io());
    stopMediaLocked();
}
