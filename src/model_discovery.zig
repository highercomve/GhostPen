//! The model service's discovery file (`models.json`): where it lives and
//! how to read it. `model_server.zig` writes it; `ghostpen say` and Research
//! read it to find the running GhostPen. Kept apart from the server so a
//! reader doesn't import the server (and, through it, the whole app).

const std = @import("std");
const builtin = @import("builtin");

/// The most a discovery file may hold.
pub const max_bytes = 64 * 1024;

/// Where other apps look for a running model service (one per user, whatever
/// app writes it): Linux `$XDG_RUNTIME_DIR/ghost/models.json` (else
/// `~/.cache/ghost/`), macOS `~/Library/Application Support/Ghost/`,
/// Windows `%LOCALAPPDATA%\Ghost\`.
pub fn path(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    const dir: []const u8 = switch (builtin.os.tag) {
        .windows => std.fs.path.join(arena, &.{ env.get("LOCALAPPDATA") orelse return null, "Ghost" }) catch return null,
        .macos => std.fs.path.join(arena, &.{ env.get("HOME") orelse return null, "Library", "Application Support", "Ghost" }) catch return null,
        else => if (env.get("XDG_RUNTIME_DIR")) |r| (if (r.len > 0) std.fs.path.join(arena, &.{ r, "ghost" }) catch return null else return null) else std.fs.path.join(arena, &.{ env.get("HOME") orelse return null, ".cache", "ghost" }) catch return null,
    };
    return std.fs.path.join(arena, &.{ dir, "models.json" }) catch null;
}

/// What a reader needs of the file (`model_server.writeDiscovery` writes it).
pub const File = struct {
    app: []const u8 = "",
    /// The process that wrote the file.
    pid: ?u32 = null,
    /// The service's address, without a trailing slash once parsed.
    url: []const u8 = "",
    capabilities: struct { embeddings: bool = false } = .{},
    models: struct { embeddings: []const u8 = "" } = .{},
};

/// A discovery file's bytes, or null: not JSON, not GhostPen's, or no
/// address. The address is not checked further: a caller that sends
/// content there asks `isLoopbackHttp` first.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) ?File {
    var file = std.json.parseFromSliceLeaky(File, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    if (!std.mem.eql(u8, file.app, "GhostPen") or file.url.len == 0) return null;
    file.url = std.mem.trimEnd(u8, file.url, "/");
    return file;
}

/// The running GhostPen's discovery file, or null when there is none (or
/// it is unreadable). A file left by a GhostPen that is gone still reads.
pub fn read(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map) ?File {
    const file_path = path(arena, env) orelse return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file_path, arena, .limited(max_bytes)) catch return null;
    return parse(arena, bytes);
}

/// True for an `http://` address on this machine (localhost, 127.x, [::1]):
/// the only kind a caller sends a user's content to.
pub fn isLoopbackHttp(url: []const u8) bool {
    const prefix = "http://";
    if (!std.ascii.startsWithIgnoreCase(url, prefix)) return false;
    const rest = url[prefix.len..];
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return false;
    const host = if (std.mem.startsWith(u8, authority, "["))
        authority[0 .. (std.mem.indexOfScalar(u8, authority, ']') orelse return false) + 1]
    else
        authority[0 .. std.mem.lastIndexOfScalar(u8, authority, ':') orelse authority.len];
    return std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "[::1]") or std.mem.startsWith(u8, host, "127.");
}

const testing = std.testing;

test "parse: GhostPen's file with an address, the slash trimmed, or nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = parse(arena,
        \\{"version":1,"app":"GhostPen","pid":7,"url":"http://127.0.0.1:8771/",
        \\ "capabilities":{"chat":true,"embeddings":true},"models":{"embeddings":"e"}}
    ).?;
    try testing.expectEqualStrings("http://127.0.0.1:8771", file.url);
    try testing.expectEqual(@as(?u32, 7), file.pid);
    try testing.expect(file.capabilities.embeddings);
    try testing.expectEqualStrings("e", file.models.embeddings);
    // The fields a reader doesn't need are optional.
    try testing.expectEqualStrings("http://h", parse(arena, "{\"app\":\"GhostPen\",\"url\":\"http://h\"}").?.url);
    try testing.expectEqual(@as(?File, null), parse(arena, "{\"app\":\"Other\",\"url\":\"http://127.0.0.1:1\"}"));
    try testing.expectEqual(@as(?File, null), parse(arena, "{\"app\":\"GhostPen\",\"url\":\"\"}"));
    try testing.expectEqual(@as(?File, null), parse(arena, "not json"));
}

test "read: the file under the runtime directory, or null without one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("XDG_RUNTIME_DIR", root);
    try testing.expectEqual(@as(?File, null), read(io, arena, &env));
    try tmp.dir.createDirPath(io, "ghost");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/models.json", .data = "{\"app\":\"GhostPen\",\"url\":\"http://localhost:9/\"}" });
    try testing.expectEqualStrings("http://localhost:9", read(io, arena, &env).?.url);
}

test "isLoopbackHttp: only this machine, only http" {
    try testing.expect(isLoopbackHttp("http://127.0.0.1:8080"));
    try testing.expect(isLoopbackHttp("http://localhost:9/v1"));
    try testing.expect(isLoopbackHttp("http://[::1]:7000"));
    try testing.expect(!isLoopbackHttp("https://127.0.0.1:8080"));
    try testing.expect(!isLoopbackHttp("http://example.com:8080"));
    try testing.expect(!isLoopbackHttp("http://127.0.0.1@evil.example"));
    try testing.expect(!isLoopbackHttp("http://localhost.evil.example"));
}
