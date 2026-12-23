//! Desktop Research: every command the Research window calls, gathered
//! from the files that own them, and what `ghostpen research` needs of
//! the app. The library owner can read all collections; grants apply only
//! to the separate MCP process.
const std = @import("std");
const oriel = @import("oriel");
const builtin = @import("builtin");
const services = @import("app_services.zig");
const store = @import("research_store.zig");
const cli = @import("research_cli.zig");
const whisper_models = @import("models.zig");
const app = @import("research_app.zig");
const library = @import("research_ui_library.zig");
const indexing = @import("research_ui_index.zig");
const capture_ui = @import("research_ui_capture.zig");
const settings = @import("research_ui_settings.zig");
const mcp_ui = @import("research_ui_mcp.zig");
const video_ui = @import("research_ui_video.zig");
const chat_ui = @import("research_ui_chat.zig");
const topics_ui = @import("research_ui_topics.zig");

pub const Progress = app.Progress;
pub const VideoProgress = video_ui.VideoProgress;
pub const AnswerChunk = chat_ui.AnswerChunk;
pub const TopicsProgress = topics_ui.TopicsProgress;
pub const videoStartup = video_ui.videoStartup;
pub const videoShutdown = video_ui.videoShutdown;

pub const Commands = struct {
    pub const research_add_video = video_ui.Commands.research_add_video;
    pub const research_run_again = video_ui.Commands.research_run_again;
    pub const research_cancel_video = video_ui.Commands.research_cancel_video;
    pub const research_video_active = video_ui.Commands.research_video_active;
    pub const research_frame_file = video_ui.Commands.research_frame_file;
    pub const research_video_helpers = video_ui.Commands.research_video_helpers;
    pub const research_list_collections = library.Commands.research_list_collections;
    pub const research_list_sources = library.Commands.research_list_sources;
    pub const research_search = library.Commands.research_search;
    pub const research_models_status = settings.Commands.research_models_status;
    pub const research_set_vision_profile = settings.Commands.research_set_vision_profile;
    pub const research_test_vision = settings.Commands.research_test_vision;
    pub const research_set_keep_media = settings.Commands.research_set_keep_media;
    pub const research_embedding_status = indexing.Commands.research_embedding_status;
    pub const research_embed_pending = indexing.Commands.research_embed_pending;
    pub const research_stop_index = indexing.Commands.research_stop_index;
    pub const research_read_evidence = library.Commands.research_read_evidence;
    pub const research_image_data = library.Commands.research_image_data;
    pub const research_describe_missing = capture_ui.Commands.research_describe_missing;
    pub const research_add_url = capture_ui.Commands.research_add_url;
    pub const research_add_file = capture_ui.Commands.research_add_file;
    pub const research_grant = mcp_ui.Commands.research_grant;
    pub const research_revoke = mcp_ui.Commands.research_revoke;
    pub const research_mcp_command = mcp_ui.Commands.research_mcp_command;
    pub const research_chat = chat_ui.Commands.research_chat;
    pub const research_ask = chat_ui.Commands.research_ask;
    pub const research_ask_stop = chat_ui.Commands.research_ask_stop;
    pub const research_delete_answer = chat_ui.Commands.research_delete_answer;
    pub const research_topics = topics_ui.Commands.research_topics;
    pub const research_add_topic = topics_ui.Commands.research_add_topic;
    pub const research_remove_topic = topics_ui.Commands.research_remove_topic;
    pub const research_rename_topic = topics_ui.Commands.research_rename_topic;
    pub const research_delete_topic = topics_ui.Commands.research_delete_topic;
    pub const research_suggest_topics = topics_ui.Commands.research_suggest_topics;
    pub const research_set_auto_topics = topics_ui.Commands.research_set_auto_topics;
};

/// What `ghostpen research` needs of the app (src/research_cli.zig `Host`).
pub const cli_host: cli.Host = .{ .prepareFn = cliPrepare, .visionProfileFn = settings.captureVisionProfile, .videoEnginesFn = video_ui.videoEngines };

fn cliPrepare(init: std.process.Init, arena: std.mem.Allocator) void {
    if (app.llmDirs(arena)) |dirs| {
        whisper_models.search_dirs = dirs.others;
    } else |_| {}
    services.context.?.shared.load(init.io, std.heap.smp_allocator);
}

test "research library commands use the database override and keep access separate from MCP grants" {
    var tmp = try store.TestDb.init();
    defer tmp.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("GHOSTPEN_RESEARCH_DB", tmp.path);
    defer app.test_env = null;
    app.test_env = &env;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const empty = try Commands.research_list_collections(arena);
    try std.testing.expectEqual(1, empty.len);
    try std.testing.expectEqual(0, empty[0].sources);
    const db = try app.openLibrary(arena);
    defer db.close();
    const published = try db.publish("Orchids", .{
        .submitted_url = "https://example.com/orchids",
        .canonical_url = "https://example.com/orchids",
        .final_url = "https://example.com/orchids",
        .title = "Ghost orchids",
        .blocks = &.{
            .{ .kind = .heading, .text = "Orchids", .start = 0, .end = 7 },
            .{ .kind = .paragraph, .text = "Ghost orchids flower at night [12].", .start = 8, .end = 42 },
        },
    });
    const sources = try Commands.research_list_sources(arena, .{ .collection_id = published.collection_id });
    try std.testing.expectEqual(1, sources.len);
    const hits = (try Commands.research_search(arena, .{ .query = "orchids", .kinds = &.{.paragraph}, .mode = .keyword })).hits;
    try std.testing.expectEqual(1, hits.len);
    try std.testing.expect(std.mem.indexOf(u8, hits[0].snippet, "\u{e000}orchids\u{e001}") != null);
    try std.testing.expectEqual(0, (try Commands.research_search(arena, .{ .query = "orchids", .collection_id = -1 })).hits.len);
    try std.testing.expect(std.mem.indexOf(u8, hits[0].snippet, "[12]") != null);
    const read = (try Commands.research_read_evidence(arena, .{ .evidence_id = hits[0].citation.evidence_id })).?;
    try std.testing.expectEqual(sources[0].first_evidence_id, read.before[0].evidence_id);
    try Commands.research_grant(arena, .{ .collection = "Orchids" });
    try std.testing.expect((try Commands.research_list_collections(arena))[1].granted);
    const client = try Commands.research_mcp_command(arena, .{ .collection = "Orchids" });
    try std.testing.expectEqualStrings("mcp", client.args[1]);
    try std.testing.expectEqualStrings(tmp.path, client.database_override.?);
    try Commands.research_revoke(arena, .{ .collection = "Orchids" });
    try std.testing.expect(!(try Commands.research_list_collections(arena))[1].granted);
    try std.testing.expectEqual(2, (try Commands.research_search(arena, .{ .query = "orchids", .mode = .keyword })).hits.len);

    const image_page = "https://example.com/image";
    const image_uri = "data:image/gif;base64,R0lGODlhEAAQAA==";
    _ = try db.publish("Orchids", .{
        .submitted_url = image_page,
        .canonical_url = image_page,
        .final_url = image_page,
        .title = "Data image",
        .blocks = &.{.{ .kind = .image, .text = "An embedded picture", .media = image_uri, .start = 0, .end = 0 }},
    });
    const pictures = (try Commands.research_search(arena, .{ .query = "embedded", .mode = .keyword })).hits;
    try std.testing.expectEqual(@as(usize, 1), pictures.len);
    try std.testing.expectEqualStrings("", pictures[0].media);
    try std.testing.expectEqualStrings("", pictures[0].citation.media);
    const picture_id = pictures[0].citation.evidence_id;
    const picture = (try Commands.research_read_evidence(arena, .{ .evidence_id = picture_id })).?;
    try std.testing.expectEqualStrings("", picture.media);
    try std.testing.expectEqualStrings(image_uri, (try Commands.research_image_data(arena, .{ .evidence_id = picture_id })).?);

    try tmp.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "reader.gif", .data = "GIF89a\x10\x00\x10\x00" });
    const base = std.fs.path.dirname(tmp.path).?;
    const local_page = try std.fmt.allocPrint(arena, "file://{s}/reader.html", .{base});
    const local_image = try std.fmt.allocPrint(arena, "file://{s}/reader.gif", .{base});
    _ = try db.publish("Orchids", .{
        .submitted_url = local_page,
        .canonical_url = local_page,
        .final_url = local_page,
        .title = "Local image",
        .blocks = &.{.{ .kind = .image, .text = "A managed illustration", .media = local_image, .start = 0, .end = 0 }},
    });
    const illustration = (try Commands.research_search(arena, .{ .query = "illustration", .mode = .keyword })).hits[0];
    try std.testing.expectEqualStrings("reader.gif", illustration.media);
    try std.testing.expectEqualStrings(image_uri, (try Commands.research_image_data(arena, .{ .evidence_id = illustration.citation.evidence_id })).?);
    try tmp.tmp.dir.deleteFile(std.testing.io, "reader.gif");
    try std.testing.expectEqualStrings(image_uri, (try Commands.research_image_data(arena, .{ .evidence_id = illustration.citation.evidence_id })).?);

    try tmp.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "orchid.html", .data = @embedFile("fixtures/research-orchid.html") });
    const fixture_path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(tmp.path).?, "orchid.html" });
    const request = try std.json.Stringify.valueAlloc(arena, .{
        .cmd = "research_add_file",
        .args = .{ .path = fixture_path, .collection = "Orchids" },
    }, .{});
    const response = try oriel.ipc.dispatch(Commands, arena, request, std.testing.io);
    const file = (try std.json.parseFromSliceLeaky(?app.Published, arena, response, .{})).?;
    try std.testing.expect(file.new_revision);
    try std.testing.expect(file.evidence_count > 0);
    const again_response = try oriel.ipc.dispatch(Commands, arena, request, std.testing.io);
    const again = (try std.json.parseFromSliceLeaky(?app.Published, arena, again_response, .{})).?;
    try std.testing.expect(!again.new_revision);
    try std.testing.expectEqual(file.revision_id, again.revision_id);
    const captured = (try Commands.research_search(arena, .{ .query = "hawkmoths", .collection_id = published.collection_id, .mode = .keyword })).hits;
    try std.testing.expectEqual(1, captured.len);
    try std.testing.expectEqual(file.source_id, captured[0].citation.source_id);
}
