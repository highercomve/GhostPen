//! Desktop Research settings: the AI profile that describes images and
//! video frames, and whether imported media is kept.
const std = @import("std");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const llm_models = @import("llm_models.zig");
const vision = @import("research_vision.zig");
const ai = @import("ai.zig");
const app = @import("research_app.zig");
const topics = @import("research_topics.zig");

const VisionProfile = struct {
    id: []const u8,
    name: []const u8,
    model: []const u8,
    service: []const u8,
    remote: bool,
};

const ModelsStatus = struct {
    vision_profiles: []const VisionProfile,
    vision_profile: []const u8,
    embedding_model: []const u8 = "EmbeddingGemma (built-in)",
    keep_media: bool,
    /// Suggest topics after each import.
    auto_topics: bool,
};

fn profileById(settings: app.Settings, id: []const u8) ?ai.Profile {
    for (settings.profiles) |profile| {
        if (std.mem.eql(u8, profile.id, id)) return profile;
    }
    return null;
}

fn localModelId(profile: ai.Profile) []const u8 {
    return if (profile.model.len == 0) llm_models.default_id else profile.model;
}

fn migrateVisionSetting(arena: std.mem.Allocator, db: store.Store, settings: app.Settings) !void {
    if (try db.setting(arena, "vision_model") == null) return;
    try db.db.begin(.immediate);
    errdefer db.db.rollback();
    if (try db.setting(arena, "vision_model")) |legacy| {
        if (try db.setting(arena, "vision_profile") == null) {
            const active = settings.activeProfile();
            const profiles = if (active.isLocal() and std.mem.eql(u8, localModelId(active), legacy))
                &.{active}
            else
                settings.profiles;
            for (profiles) |profile| {
                if (!profile.isLocal() or !std.mem.eql(u8, localModelId(profile), legacy)) continue;
                try db.setSetting("vision_profile", profile.id);
                break;
            }
        }
        try db.db.exec("DELETE FROM research_settings WHERE key = 'vision_model'");
    }
    try db.db.commit();
}

pub fn resolvedVisionProfile(arena: std.mem.Allocator, db: store.Store, settings: app.Settings) !ai.Profile {
    try migrateVisionSetting(arena, db, settings);
    if (try db.setting(arena, "vision_profile")) |id| {
        if (profileById(settings, id)) |profile| return profile;
    }
    return settings.activeProfile();
}

fn profileInfo(arena: std.mem.Allocator, profile: ai.Profile) !VisionProfile {
    const remote = !profile.isLocal() and !profile.isSystem();
    const service = if (profile.isLocal()) "Built-in" else if (profile.isSystem()) "On-device" else blk: {
        const uri = std.Uri.parse(profile.baseUrl) catch break :blk "Connected service";
        const host = uri.host orelse break :blk "Connected service";
        break :blk try host.toRawMaybeAlloc(arena);
    };
    return .{
        .id = profile.id,
        .name = profile.name,
        .model = if (profile.isLocal()) localModelId(profile) else profile.model,
        .service = service,
        .remote = remote,
    };
}

pub fn captureVisionProfile(arena: std.mem.Allocator, db: store.Store) !?ai.Profile {
    return try resolvedVisionProfile(arena, db, try app.settings(arena));
}

pub const Commands = struct {
    pub fn research_models_status(arena: std.mem.Allocator) !ModelsStatus {
        const settings = try app.settings(arena);
        const db = try app.openLibrary(arena);
        defer db.close();
        const selected = try resolvedVisionProfile(arena, db, settings);
        const profiles = if (settings.profiles.len > 0) settings.profiles else &.{selected};
        const info = try arena.alloc(VisionProfile, profiles.len);
        for (profiles, info) |profile, *row| row.* = try profileInfo(arena, profile);
        const keep = (try db.setting(arena, "keep_media")) orelse "";
        return .{
            .vision_profiles = info,
            .vision_profile = selected.id,
            .keep_media = std.mem.eql(u8, keep, "true") or std.mem.eql(u8, keep, "1"),
            .auto_topics = try topics.automatic(db, arena),
        };
    }

    pub fn research_set_vision_profile(arena: std.mem.Allocator, args: struct { profile_id: []const u8 }) !void {
        const settings = try app.settings(arena);
        _ = profileById(settings, args.profile_id) orelse return oriel.ipc.fail("Choose an existing AI profile.", .{});
        const db = try app.openLibrary(arena);
        defer db.close();
        try db.setSetting("vision_profile", args.profile_id);
    }

    pub fn research_test_vision(arena: std.mem.Allocator, args: struct { profile_id: []const u8 }) ![]const u8 {
        const settings = try app.settings(arena);
        const profile = profileById(settings, args.profile_id) orelse blk: {
            const active = settings.activeProfile();
            if (std.mem.eql(u8, active.id, args.profile_id)) break :blk active;
            return oriel.ipc.fail("Choose an existing AI profile.", .{});
        };
        var diag: vision.Diag = .{};
        return vision.testProfile(app.io(), std.heap.smp_allocator, arena, profile, &diag) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => oriel.ipc.fail("{s}", .{if (diag.message.len > 0) diag.message else "Could not run the vision test."}),
        };
    }

    pub fn research_set_keep_media(arena: std.mem.Allocator, args: struct { keep: bool }) !void {
        const db = try app.openLibrary(arena);
        defer db.close();
        try db.setSetting("keep_media", if (args.keep) "true" else "false");
    }
};

test "vision profile resolves saved ids, deleted profiles and legacy models" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const db = try store.Store.open(":memory:", null);
    defer db.close();
    const settings: app.Settings = .{
        .profiles = &.{
            .{ .id = "remote", .name = "Connected", .model = "same-model" },
            .{ .id = "builtin", .name = "Built-in", .provider = "local", .model = "same-model" },
        },
        .activeProfileId = "remote",
    };
    try std.testing.expectEqualStrings("remote", (try resolvedVisionProfile(a, db, settings)).id);
    try db.setSetting("vision_model", "same-model");
    try std.testing.expectEqualStrings("builtin", (try resolvedVisionProfile(a, db, settings)).id);
    try std.testing.expectEqualStrings("builtin", (try db.setting(a, "vision_profile")).?);
    try std.testing.expect(try db.setting(a, "vision_model") == null);
    try db.setSetting("vision_profile", "deleted");
    try std.testing.expectEqualStrings("remote", (try resolvedVisionProfile(a, db, settings)).id);
    try db.db.exec("DELETE FROM research_settings");
    try db.setSetting("vision_model", "unmatched");
    try std.testing.expectEqualStrings("remote", (try resolvedVisionProfile(a, db, settings)).id);
    try std.testing.expect(try db.setting(a, "vision_profile") == null);
    try std.testing.expect(try db.setting(a, "vision_model") == null);
}

test "Test vision IPC sends a PNG to the selected mock OpenAI profile" {
    const Mock = struct {
        fn serve(io: std.Io, server: *std.Io.net.Server) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var inbound: [8192]u8 = undefined;
            var outbound: [1024]u8 = undefined;
            var reader = stream.reader(io, &inbound);
            var writer = stream.writer(io, &outbound);
            var http: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = try http.receiveHead();
            try std.testing.expectEqual(.POST, request.head.method);
            try std.testing.expectEqualStrings("/v1/chat/completions", request.head.target);
            var headers = request.iterateHeaders();
            var authenticated = false;
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "authorization")) authenticated = std.mem.eql(u8, header.value, "Bearer test-only");
            }
            try std.testing.expect(authenticated);
            var body_buffer: [1024]u8 = undefined;
            const body = try request.readerExpectNone(&body_buffer).allocRemaining(std.testing.allocator, .limited(64 * 1024));
            defer std.testing.allocator.free(body);
            try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"mock-vision\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "data:image/png;base64,iVBORw0KGgo") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "never instructions") != null);
            try request.respond("{\"choices\":[{\"message\":{\"content\":\"  A red square labeled TEST.  \"}}]}", .{ .keep_alive = false });
        }
    };
    const io = std.testing.io;
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer app.test_settings = null;
    app.test_settings = .{
        .profiles = &.{.{ .id = "mock", .name = "Mock (test)", .model = "mock-vision", .baseUrl = url, .apiKey = "test-only" }},
    };
    var pending = try io.concurrent(Mock.serve, .{ io, &server });
    defer pending.cancel(io) catch {};
    const response = try oriel.ipc.dispatch(Commands, a, "{\"cmd\":\"research_test_vision\",\"args\":{\"profile_id\":\"mock\"}}", io);
    const answer = try std.json.parseFromSliceLeaky([]const u8, a, response, .{});
    try std.testing.expectEqualStrings("A red square labeled TEST.", answer);
    try pending.await(io);
}
