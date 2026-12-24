//! Desktop Research commands that read the library: collections, sources,
//! search and evidence. The library owner reads every collection; grants
//! apply only to the separate MCP process.
const std = @import("std");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const images = @import("research_images.zig");
const embed = @import("research_embed.zig");
const app = @import("research_app.zig");
const indexing = @import("research_ui_index.zig");
const topics = @import("research_topics.zig");

const LibrarySource = struct {
    source: store.Source,
    first_evidence_id: i64,
    /// Imported as a video: it has a transcript, subtitles or frames.
    video: bool,
    topics: []const topics.Topic,
    /// The collection it was first saved to: where running it again saves.
    collection: []const u8,
};

const SearchArgs = struct {
    query: []const u8,
    collection_id: ?i64 = null,
    /// Only sources with this topic.
    topic_id: ?i64 = null,
    kinds: ?[]const store.Kind = null,
    provenance: ?store.Provenance = null,
    mode: enum { auto, keyword, hybrid } = .auto,
};

const SearchResult = struct {
    hits: []const store.Hit,
    search_mode: store.SearchMode = .keyword,
    fallback: ?[]const u8 = null,
};

fn listSources(db: store.Store, arena: std.mem.Allocator, collection: ?i64) ![]const LibrarySource {
    const sources = try db.listSources(arena, try app.libraryScope(db, arena, collection), store.max_sources);
    const result = try arena.alloc(LibrarySource, sources.len);
    const first = try db.db.prepare("SELECT id FROM evidence WHERE revision_id = ?1 ORDER BY ordinal LIMIT 1");
    defer first.finalize();
    const timed = try db.db.prepare("SELECT EXISTS (SELECT 1 FROM evidence WHERE revision_id = ?1 AND kind IN ('transcript', 'subtitle', 'frame'))");
    defer timed.finalize();
    const home = try db.db.prepare("SELECT c.name FROM memberships m JOIN collections c ON c.id = m.collection_id WHERE m.source_id = ?1 ORDER BY c.id LIMIT 1");
    defer home.finalize();
    for (result, sources) |*entry, source| {
        try home.bindInt(1, source.source_id);
        try first.bindInt(1, source.revision_id);
        try timed.bindInt(1, source.revision_id);
        entry.* = .{
            .source = source,
            .first_evidence_id = if (try first.step()) first.columnInt(0) else 0,
            .video = try timed.step() and timed.columnInt(0) != 0,
            .topics = try topics.ofSource(db.db, arena, source.source_id),
            .collection = if (try home.step()) try arena.dupe(u8, home.columnText(0)) else store.default_collection,
        };
        first.reset();
        timed.reset();
        home.reset();
    }
    return result;
}

fn filterOf(db: store.Store, arena: std.mem.Allocator, args: SearchArgs) !store.Filter {
    return .{
        .kinds_json = if (args.kinds) |kinds| try std.json.Stringify.valueAlloc(arena, kinds, .{}) else null,
        .desktop_markers = true,
        .provenance = args.provenance,
        .sources_json = if (args.topic_id) |id| try topics.sourcesJson(db.db, arena, id) else null,
    };
}

fn searchKeyword(db: store.Store, arena: std.mem.Allocator, scope: store.Scope, args: SearchArgs) ![]const store.Hit {
    return db.searchFiltered(arena, scope, .{ .text = args.query, .limit = store.max_search_limit, .filter = try filterOf(db, arena, args) });
}

fn search(db: store.Store, arena: std.mem.Allocator, args: SearchArgs, availability: indexing.EmbeddingStatus, service: embed.Embedder) !SearchResult {
    const scope = try app.libraryScope(db, arena, args.collection_id);
    if (args.mode == .keyword or scope.ids.len == 0)
        return .{ .hits = try searchKeyword(db, arena, scope, args) };
    var vector: ?store.QueryVector = null;
    const initial = if (availability.service == .ready) try indexing.checkEmbeddings(arena, service, args.query, &vector) else availability;
    const status = try indexing.withCoverage(arena, initial, try db.coverage(arena, scope), vector);
    if (status.reason) |reason|
        return .{ .hits = try searchKeyword(db, arena, scope, args), .fallback = reason };
    const found = try db.searchHybridFiltered(arena, scope, .{ .text = args.query, .limit = store.max_search_limit, .vector = vector, .filter = try filterOf(db, arena, args) });
    if (found.mode == .keyword)
        return .{ .hits = try searchKeyword(db, arena, scope, args), .fallback = found.fallback.message() };
    return .{ .hits = found.hits, .search_mode = .hybrid };
}

pub const Commands = struct {
    pub fn research_list_collections(arena: std.mem.Allocator) ![]const store.Collection {
        const db = try app.openLibrary(arena);
        defer db.close();
        return db.collections(arena);
    }

    pub fn research_list_sources(arena: std.mem.Allocator, args: struct { collection_id: ?i64 = null }) ![]const LibrarySource {
        const db = try app.openLibrary(arena);
        defer db.close();
        return listSources(db, arena, args.collection_id);
    }

    pub fn research_search(arena: std.mem.Allocator, args: SearchArgs) !SearchResult {
        const db = try app.openLibrary(arena);
        defer db.close();
        var service = indexing.embeddingService(embed.ServiceEmbedder.query_timeout_ms);
        const availability = if (args.mode == .keyword)
            indexing.EmbeddingStatus{ .service = .ready, .embedded = 0, .pending = 0 }
        else
            try indexing.serviceStatus(arena);
        var result = try search(db, arena, args, availability, service.embedder());
        const hits = try arena.dupe(store.Hit, result.hits);
        for (hits) |*hit| {
            if (hit.kind != .image) continue;
            try @import("research_mcp.zig").clipMedia(arena, hit);
            try @import("research_mcp.zig").clipMedia(arena, &hit.citation);
        }
        result.hits = hits;
        return result;
    }

    pub fn research_read_evidence(arena: std.mem.Allocator, args: struct { evidence_id: i64, context: usize = 2, whole_source: bool = false }) !?store.Evidence {
        const db = try app.openLibrary(arena);
        defer db.close();
        const context = if (args.whole_source) store.whole_source else args.context;
        var evidence = (try db.readEvidence(arena, try db.everything(arena), args.evidence_id, context)) orelse return null;
        const clip = @import("research_mcp.zig").clipMedia;
        if (evidence.kind == .image) {
            try clip(arena, &evidence);
            try clip(arena, &evidence.citation);
        }
        const before = try arena.dupe(store.Neighbour, evidence.before);
        const after = try arena.dupe(store.Neighbour, evidence.after);
        for (before) |*entry| if (entry.kind == .image) try clip(arena, entry);
        for (after) |*entry| if (entry.kind == .image) try clip(arena, entry);
        evidence.before = before;
        evidence.after = after;
        return evidence;
    }

    pub fn research_image_data(arena: std.mem.Allocator, args: struct { evidence_id: i64 }) !?[]const u8 {
        const db = try app.openLibrary(arena);
        defer db.close();
        const q = try db.db.prepare(
            \\SELECT s.canonical_url, e.media FROM evidence e
            \\JOIN revisions r ON r.id = e.revision_id JOIN sources s ON s.id = r.source_id
            \\WHERE e.id = ?1 AND e.kind = 'image'
        );
        defer q.finalize();
        try q.bindInt(1, args.evidence_id);
        if (!try q.step()) return null;
        const data = images.readerImage(.{ .io = app.io(), .gpa = oriel.gpa, .env = app.env(), .cache_dir = try app.imageCacheDir(arena) }, arena, .{ .source = q.columnText(0), .url = q.columnText(1) }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return data;
    }
};

test "search fallback prefers service errors, then model changes, and uses partial coverage" {
    const Fake = struct {
        var unit: [store.vector_dims]f32 = .{1} ++ .{0} ** (store.vector_dims - 1);
        fn embedFn(ctx: ?*anyopaque, arena: std.mem.Allocator, texts: []const []const u8, diag: *embed.Diag) embed.EmbedError!embed.Batch {
            const digest: *[]const u8 = @ptrCast(@alignCast(ctx.?));
            if (digest.len == 0) {
                diag.message = "The embedding request timed out";
                return error.EmbedUnavailable;
            }
            const vectors = try arena.alloc([]const f32, texts.len);
            const tokens = try arena.alloc(usize, texts.len);
            @memset(vectors, &unit);
            @memset(tokens, 1);
            return .{ .vectors = vectors, .tokens = tokens, .n_ctx = 32, .model = "fake", .digest = digest.* };
        }
    };
    var tmp = try store.TestDb.init();
    defer tmp.deinit();
    const db = try store.Store.open(tmp.path, null);
    defer db.close();
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const scope = try db.everything(arena);
    var digest: []const u8 = "";
    const service: embed.Embedder = .{ .ctx = @ptrCast(&digest), .embedFn = Fake.embedFn };
    var status: indexing.EmbeddingStatus = .{ .service = .not_downloaded, .embedded = 0, .pending = 0 };
    const missing = try indexing.indexScope(db, arena, scope, status, service);
    try std.testing.expect(std.mem.startsWith(u8, missing.reason.?, "Install embeddinggemma"));
    status.service = .service_not_running;
    const stopped = try indexing.indexScope(db, arena, scope, status, service);
    try std.testing.expectEqualStrings("Start or restart the GhostPen model service, then index again.", stopped.reason.?);

    const saved = try db.publish(store.default_collection, .{
        .submitted_url = "https://example.com",
        .canonical_url = "https://example.com",
        .final_url = "https://example.com",
        .title = "Orchid",
        .blocks = &.{
            .{ .kind = .heading, .text = "Orchid", .start = 0, .end = 6 },
            .{ .kind = .paragraph, .text = "Orchid [12]", .start = 7, .end = 18 },
        },
    });
    status.service = .ready;
    const args: SearchArgs = .{ .query = "orchid", .mode = .hybrid };
    const offline = try search(db, arena, args, status, service);
    try std.testing.expectEqual(store.SearchMode.keyword, offline.search_mode);
    try std.testing.expectEqualStrings("The embedding request timed out", offline.fallback.?);
    try std.testing.expectEqualStrings(offline.fallback.?, (try indexing.indexScope(db, arena, scope, status, service)).reason.?);
    digest = "sha256:old";
    const pending = try search(db, arena, args, status, service);
    try std.testing.expectEqualStrings("Vectors pending: 2", pending.fallback.?);
    const generation = try db.ensureGeneration(arena, .{
        .model = "fake",
        .model_digest = digest,
        .prefix_version = embed.prefix_version,
        .chunker_version = embed.chunker_version,
    });
    const rows = try db.pendingEvidence(arena, scope, generation.id, 0, 10);
    _ = try db.attachVectors(generation.id, &.{.{
        .evidence_id = rows[0].evidence_id,
        .revision_id = saved.revision_id,
        .char_start = 0,
        .char_end = 6,
        .tokens = 1,
        .vector = &Fake.unit,
    }});
    try std.testing.expect(try db.promoteGeneration(generation.id));
    digest = "sha256:new";
    try std.testing.expectEqualStrings("Embedding model changed", (try search(db, arena, args, status, service)).fallback.?);
    digest = "sha256:old";
    const partial = try search(db, arena, .{ .query = args.query, .mode = args.mode, .kinds = &.{.paragraph} }, status, service);
    try std.testing.expectEqual(store.SearchMode.hybrid, partial.search_mode);
    try std.testing.expectEqual(1, partial.hits.len);
    try std.testing.expectEqualStrings("\u{e000}Orchid\u{e001} [12]", partial.hits[0].snippet);
    try std.testing.expect((try indexing.indexScope(db, arena, scope, status, service)).ready);

    // A topic narrows both ways of searching to its sources.
    _ = try topics.add(db.db, saved.source_id, &.{"Plants"});
    const plants = (try listSources(db, arena, null))[0].topics;
    try std.testing.expectEqualStrings("Plants", plants[0].name);
    for ([_]@FieldType(SearchArgs, "mode"){ .keyword, .hybrid }) |mode| {
        const inside = try search(db, arena, .{ .query = args.query, .mode = mode, .topic_id = plants[0].id }, status, service);
        try std.testing.expect(inside.hits.len > 0);
        const outside = try search(db, arena, .{ .query = args.query, .mode = mode, .topic_id = plants[0].id + 1 }, status, service);
        try std.testing.expectEqual(0, outside.hits.len);
    }
}

test "a source with timed passages is listed as a video, a page is not" {
    var tmp = try store.TestDb.init();
    defer tmp.deinit();
    const db = try store.Store.open(tmp.path, null);
    defer db.close();
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    for ([_]struct { []const u8, store.Kind }{ .{ "https://example.com/page", .paragraph }, .{ "https://example.com/video", .transcript } }) |entry| {
        _ = try db.publish(store.default_collection, .{
            .submitted_url = entry[0],
            .canonical_url = entry[0],
            .final_url = entry[0],
            .title = entry[0],
            .blocks = &.{.{ .kind = entry[1], .text = "Hello", .start = 0, .end = 5 }},
        });
    }
    const listed = try listSources(db, arena, null);
    try std.testing.expectEqual(2, listed.len);
    for (listed) |entry| try std.testing.expectEqualStrings(store.default_collection, entry.collection);
    for (listed) |entry|
        try std.testing.expectEqual(std.mem.endsWith(u8, entry.source.final_url, "/video"), entry.video);
}
