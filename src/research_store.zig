//! Research's evidence store: one SQLite file (`<data dir>/GhostPen/
//! Research/research.db`, or `GHOSTPEN_RESEARCH_DB`) holding sources, their
//! immutable revisions, the evidence blocks of each revision and an FTS5
//! index over the evidence of every source's current revision.
//!
//! One writer (`ghostpen research add`) publishes a revision in a single
//! transaction; readers (the MCP server, `ghostpen research search`) open
//! the file read-only and see either the old revision or the new one, never
//! half of it. Every read takes the collections it may see and filters on
//! them inside the SQL, so an evidence ID outside them reads exactly like
//! one that doesn't exist.
//!
//! Vectors (src/research_embed.zig makes them) are attached after the
//! publish, in their own transaction: a revision is searchable by keyword
//! at once and by meaning when its vectors arrive. They belong to a
//! generation: one embedding model file, prefix and chunker version. One
//! generation is active (what search reads); a different model builds a new
//! one beside it, which takes over when it covers every current revision.
//! Hybrid search is an exact cosine scan over the scope's vectors fused
//! with BM25 by reciprocal rank (GhostReel's formula and constant).
//!
//! This file is the store's face: the `Store` handle and every type a
//! caller names. The work is in its parts: research_schema.zig (the
//! migrations), research_collections.zig (names, grants, scopes),
//! research_publish.zig, research_vectors.zig and research_search.zig,
//! over the shared types of research_types.zig.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("research_types.zig");
const schema = @import("research_schema.zig");
const collection_rows = @import("research_collections.zig");
const publishing = @import("research_publish.zig");
const vector_rows = @import("research_vectors.zig");
const searching = @import("research_search.zig");

pub const schema_version = schema.schema_version;
const migrations = schema.migrations;
pub const default_collection = types.default_collection;
pub const max_search_limit = types.max_search_limit;
pub const max_context = types.max_context;
pub const whole_source = searching.whole_source;
pub const max_sources = types.max_sources;
pub const vector_dims = types.vector_dims;
pub const rrf_k = types.rrf_k;
pub const hybrid_candidates = types.hybrid_candidates;
pub const Error = types.Error;
pub const Kind = types.Kind;
pub const Provenance = types.Provenance;
pub const Block = types.Block;
pub const Capture = types.Capture;
pub const Published = types.Published;
pub const Scope = types.Scope;
pub const Citation = types.Citation;
pub const Hit = types.Hit;
pub const Neighbour = types.Neighbour;
pub const Evidence = types.Evidence;
pub const Source = types.Source;
pub const Collection = types.Collection;
pub const Manifest = types.Manifest;
pub const GenerationStatus = types.GenerationStatus;
pub const Generation = types.Generation;
pub const Pending = types.Pending;
pub const VectorRow = types.VectorRow;
pub const Attached = types.Attached;
pub const Coverage = types.Coverage;
pub const SearchMode = types.SearchMode;
pub const Fallback = types.Fallback;
pub const QueryVector = types.QueryVector;
pub const Search = types.Search;
pub const Fused = types.Fused;
pub const Filter = types.Filter;
pub const Query = types.Query;

pub const NameProblem = collection_rows.NameProblem;
pub const nameProblem = collection_rows.nameProblem;
pub const contentHash = publishing.contentHash;
pub const dot = searching.dot;
pub const fuse = searching.fuse;
pub const ftsQuery = searching.ftsQuery;

/// How long a statement waits for the other process's lock.
const busy_timeout_ms = 5_000;

/// The database path: `GHOSTPEN_RESEARCH_DB` when set (tests, smoke runs),
/// else `<data_dir>/Research/research.db`. `data_dir` is GhostPen's app
/// data folder (`oriel.paths.appData`). Owned by the caller.
pub fn dbPath(gpa: std.mem.Allocator, env_override: ?[]const u8, data_dir: []const u8) ![:0]u8 {
    if (env_override) |p| if (p.len > 0) return gpa.dupeZ(u8, p);
    return std.fs.path.joinZ(gpa, &.{ data_dir, "Research", "research.db" });
}

pub const Store = struct {
    db: sqlite.Db,
    /// Tests: fail a publish after this many evidence rows went in.
    fail_after_evidence: ?usize = null,

    /// The writer's connection: creates the file and brings the schema up
    /// to date. The folder must exist.
    pub fn open(path: [:0]const u8, diag: ?*sqlite.OpenDiag) Error!Store {
        const db = try sqlite.Db.open(path, .read_write_create, diag);
        errdefer db.close();
        db.busyTimeout(busy_timeout_ms);
        // WAL: readers keep their snapshot while the writer publishes.
        try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;");
        try schema.migrate(db);
        return .{ .db = db };
    }

    /// A reader's connection (the MCP server): SQLite refuses every write
    /// through it. Fails with `SqliteCantOpen` when there is no database
    /// yet and `ResearchSchemaMismatch` when it isn't this version's.
    pub fn openReadOnly(path: [:0]const u8, diag: ?*sqlite.OpenDiag) Error!Store {
        const db = try sqlite.Db.open(path, .read_only, diag);
        errdefer db.close();
        db.busyTimeout(busy_timeout_ms);
        try db.exec("PRAGMA query_only=ON;");
        const version = (try db.queryInt("PRAGMA user_version")) orelse 0;
        if (version < schema.oldest_readable or version > schema_version) return error.ResearchSchemaMismatch;
        return .{ .db = db };
    }

    pub fn close(self: Store) void {
        self.db.close();
    }

    /// SQLite's sentence for the last failure.
    pub fn errmsg(self: Store) []const u8 {
        return self.db.errmsg();
    }

    // ---- writing (research_publish.zig, research_collections.zig) --------

    /// Publish `capture` into `collection` (created when new), all of it or
    /// none; content identical to the current revision adds no revision.
    pub fn publish(self: Store, collection: []const u8, capture: Capture) Error!Published {
        return publishing.publish(self.db, self.fail_after_evidence, collection, capture);
    }

    pub const ImageSource = publishing.ImageSource;

    /// The sources of `scope` (or the one named) with images not described yet.
    pub fn imageSources(self: Store, arena: std.mem.Allocator, scope: Scope, source_id: ?i64) Error![]i64 {
        return publishing.imageSources(self.db, arena, scope, source_id);
    }

    /// A source's current revision as a capture, to describe its images.
    pub fn imageSource(self: Store, arena: std.mem.Allocator, id: i64) Error!?ImageSource {
        return publishing.imageSource(self.db, arena, id);
    }

    /// One Research setting (`research_settings`); null when it was never set.
    pub fn setting(self: Store, arena: std.mem.Allocator, key: []const u8) !?[]const u8 {
        const q = try self.db.prepare("SELECT value FROM research_settings WHERE key = ?1");
        defer q.finalize();
        try q.bindText(1, key);
        return if (try q.step()) try arena.dupe(u8, q.columnText(0)) else null;
    }

    pub fn setSetting(self: Store, key: []const u8, value: []const u8) !void {
        const q = try self.db.prepare(
            "INSERT INTO research_settings (key, value) VALUES (?1, ?2) " ++
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        );
        defer q.finalize();
        try q.bindText(1, key);
        try q.bindText(2, value);
        _ = try q.step();
    }

    /// Let MCP clients read `collection` or stop them; false when there is
    /// no such collection.
    pub fn setGrant(self: Store, collection: []const u8, granted: bool) Error!bool {
        return collection_rows.setGrant(self.db, collection, granted);
    }

    // ---- vectors (research_vectors.zig) ----------------------------------

    /// The generation of `manifest`, made when new.
    pub fn ensureGeneration(self: Store, arena: std.mem.Allocator, manifest: Manifest) Error!Generation {
        return vector_rows.ensureGeneration(self.db, arena, manifest);
    }

    /// Write the vectors of some blocks into `generation_id`, all or none.
    pub fn attachVectors(self: Store, generation_id: i64, rows: []const VectorRow) Error!Attached {
        return vector_rows.attachVectors(self.db, generation_id, rows);
    }

    /// Make a building generation the active one once it covers every
    /// current revision; true when `generation_id` is active now.
    pub fn promoteGeneration(self: Store, generation_id: i64) Error!bool {
        return vector_rows.promoteGeneration(self.db, generation_id);
    }

    /// The generation search reads, or null before the first vectors.
    pub fn activeGeneration(self: Store, arena: std.mem.Allocator) Error!?Generation {
        return vector_rows.activeGeneration(self.db, arena);
    }

    /// Up to `limit` blocks of the scope without a vector in
    /// `generation_id`, in ID order from `after_id` on.
    pub fn pendingEvidence(self: Store, arena: std.mem.Allocator, scope: Scope, generation_id: i64, after_id: i64, limit: usize) Error![]Pending {
        return vector_rows.pendingEvidence(self.db, arena, scope, generation_id, after_id, limit);
    }

    /// How many blocks of the scope have vectors in the active generation.
    pub fn coverage(self: Store, arena: std.mem.Allocator, scope: Scope) Error!Coverage {
        return vector_rows.coverage(self.db, arena, scope);
    }

    // ---- reading (research_search.zig, research_collections.zig) ---------

    /// Keyword search over the scope's current revisions, best match first.
    pub fn search(self: Store, arena: std.mem.Allocator, scope: Scope, query: []const u8, limit: usize) Error![]Hit {
        return searching.keyword(self.db, arena, scope, .{ .text = query, .limit = limit });
    }

    /// `search`, narrowed by `query.filter`.
    pub fn searchFiltered(self: Store, arena: std.mem.Allocator, scope: Scope, query: Query) Error![]Hit {
        return searching.keyword(self.db, arena, scope, query);
    }

    /// Search by keyword and, with a query vector of the active
    /// generation's model, by meaning too; without one it is `search`, and
    /// the result's `fallback` says why.
    pub fn searchHybrid(self: Store, arena: std.mem.Allocator, scope: Scope, query: []const u8, query_vector: ?QueryVector, limit: usize) Error!Search {
        return searching.hybrid(self.db, arena, scope, .{ .text = query, .limit = limit, .vector = query_vector });
    }

    /// `searchHybrid`, narrowed by `query.filter`.
    pub fn searchHybridFiltered(self: Store, arena: std.mem.Allocator, scope: Scope, query: Query) Error!Search {
        return searching.hybrid(self.db, arena, scope, query);
    }

    /// The `n` blocks of the scope nearest to `query` in `generation_id`.
    pub fn vectorCandidates(self: Store, arena: std.mem.Allocator, scope: Scope, generation_id: i64, query: []const f32, n: usize) Error![]i64 {
        return searching.vectorCandidates(self.db, arena, scope, .{ .generation_id = generation_id, .vector = query, .n = n });
    }

    /// One evidence block with up to `context` blocks on each side; null
    /// when it doesn't exist or is outside `scope`.
    pub fn readEvidence(self: Store, arena: std.mem.Allocator, scope: Scope, evidence_id: i64, context: usize) Error!?Evidence {
        return searching.readEvidence(self.db, arena, scope, evidence_id, context);
    }

    /// The sources of `scope` with their current revision, newest first.
    pub fn listSources(self: Store, arena: std.mem.Allocator, scope: Scope, limit: usize) Error![]Source {
        return searching.listSources(self.db, arena, scope, limit);
    }

    /// A collection by name, or by its number written out ("3").
    pub fn collectionId(self: Store, name_or_id: []const u8) Error!?i64 {
        return collection_rows.collectionId(self.db, name_or_id);
    }

    /// Every collection, with whether MCP clients may read it.
    pub fn collections(self: Store, arena: std.mem.Allocator) Error![]Collection {
        return collection_rows.collections(self.db, arena);
    }

    /// Every collection, granted or not: the user's own scope.
    pub fn everything(self: Store, arena: std.mem.Allocator) Error!Scope {
        return collection_rows.everything(self.db, arena);
    }

    /// What an MCP client may see now, cut down to `requested`.
    pub fn grantedScope(self: Store, arena: std.mem.Allocator, requested: ?[]const i64) Error!Scope {
        return collection_rows.grantedScope(self.db, arena, requested);
    }
};

// ---- tests ---------------------------------------------------------------

/// A database file in a temp folder, removed with it.
pub const TestDb = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    pub fn init() !TestDb {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(std.testing.io, &buf);
        return .{ .tmp = tmp, .path = try std.fs.path.joinZ(std.testing.allocator, &.{ buf[0..n], "research.db" }) };
    }

    pub fn deinit(self: *TestDb) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

const test_blocks = [_]Block{
    .{ .kind = .heading, .heading = "Ghost orchids", .anchor = "ghost-orchids", .text = "Ghost orchids", .start = 0, .end = 13 },
    .{ .kind = .paragraph, .heading = "Ghost orchids", .anchor = "ghost-orchids", .text = "The ghost orchid has no leaves and feeds through its roots.", .start = 15, .end = 73 },
    .{ .kind = .list, .heading = "Ghost orchids", .anchor = "ghost-orchids", .text = "- Florida\n- Cuba", .start = 75, .end = 91 },
    .{ .kind = .paragraph, .heading = "Ghost orchids", .anchor = "ghost-orchids", .text = "Pollination is done by the giant sphinx moth.", .start = 93, .end = 138 },
};

fn testCapture(url: []const u8, blocks: []const Block) Capture {
    return .{ .submitted_url = url, .canonical_url = url, .final_url = url, .title = "Orchids", .blocks = blocks };
}

fn count(store: Store, comptime table: []const u8) !i64 {
    return (try store.db.queryInt("SELECT count(*) FROM " ++ table)).?;
}

test "publish, search and read evidence: the citation matches" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    const pub1 = try store.publish(default_collection, testCapture("https://example.org/orchids", &test_blocks));
    try std.testing.expect(pub1.new_revision);
    try std.testing.expectEqual(@as(usize, 4), pub1.evidence_count);

    const reader = try Store.openReadOnly(t.path, null);
    defer reader.close();
    const scope = try reader.everything(arena);
    const hits = try reader.search(arena, scope, "sphinx moth", 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("Orchids", hits[0].citation.source_title);
    try std.testing.expectEqualStrings("https://example.org/orchids", hits[0].citation.final_url);
    try std.testing.expectEqual(pub1.revision_id, hits[0].citation.revision_id);
    try std.testing.expect(std.mem.indexOf(u8, hits[0].snippet, "[sphinx]") != null);

    const ev = (try reader.readEvidence(arena, scope, hits[0].citation.evidence_id, 1)).?;
    try std.testing.expectEqualDeep(hits[0].citation, ev.citation);
    try std.testing.expectEqualStrings("Pollination is done by the giant sphinx moth.", ev.text);
    try std.testing.expect(ev.current);
    try std.testing.expectEqual(@as(usize, 1), ev.before.len);
    try std.testing.expectEqualStrings("- Florida\n- Cuba", ev.before[0].text);
    try std.testing.expectEqual(@as(usize, 0), ev.after.len);
    // The desktop reader asks for the whole source around the block.
    const whole = (try reader.readEvidence(arena, scope, hits[0].citation.evidence_id, whole_source)).?;
    try std.testing.expectEqual(@as(usize, 3), whole.before.len + whole.after.len);
    try std.testing.expectEqualStrings("- Florida\n- Cuba", whole.before[whole.before.len - 1].text);

    // The reader's connection can't write.
    try std.testing.expectError(error.SqliteReadOnly, reader.db.exec("DELETE FROM evidence"));
    const sources = try reader.listSources(arena, scope, 10);
    try std.testing.expectEqual(@as(usize, 1), sources.len);
    try std.testing.expectEqual(@as(i64, 4), sources[0].evidence_count);
}

test "unchanged content adds no revision; changed content replaces the indexed one" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    const url = "https://example.org/orchids";
    const first = try store.publish(default_collection, testCapture(url, &test_blocks));
    const again = try store.publish(default_collection, testCapture(url, &test_blocks));
    try std.testing.expect(!again.new_revision);
    try std.testing.expectEqual(first.revision_id, again.revision_id);
    try std.testing.expectEqual(@as(i64, 1), try count(store, "revisions"));
    try std.testing.expectEqual(@as(i64, 4), try count(store, "evidence"));

    const scope = try store.everything(arena);
    const old_hit = (try store.search(arena, scope, "sphinx", 5))[0];

    const changed = [_]Block{
        .{ .kind = .paragraph, .text = "The ghost orchid is pollinated by several hawkmoths.", .start = 0, .end = 52 },
    };
    const second = try store.publish(default_collection, testCapture(url, &changed));
    try std.testing.expect(second.new_revision);
    try std.testing.expectEqual(@as(i64, 1), try count(store, "sources"));
    try std.testing.expectEqual(@as(i64, 2), try count(store, "revisions"));
    // Search sees the new revision only; the old citation still reads.
    try std.testing.expectEqual(@as(usize, 0), (try store.search(arena, scope, "sphinx", 5)).len);
    try std.testing.expectEqual(@as(usize, 1), (try store.search(arena, scope, "hawkmoths", 5)).len);
    const old = (try store.readEvidence(arena, scope, old_hit.citation.evidence_id, 0)).?;
    try std.testing.expect(!old.current);
    try std.testing.expectEqual(first.revision_id, old.citation.revision_id);
    try store.db.exec("INSERT INTO evidence_fts(evidence_fts) VALUES ('integrity-check')");
}

test "a publish that fails midway leaves no rows behind" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var store = try Store.open(t.path, null);
    defer store.close();
    store.fail_after_evidence = 2;
    try std.testing.expectError(error.ResearchInjectedFault, store.publish("plants", testCapture("https://example.org/a", &test_blocks)));
    inline for (.{ "sources", "revisions", "evidence", "memberships", "evidence_fts" }) |table| {
        try std.testing.expectEqual(@as(i64, 0), try count(store, table));
    }
    try std.testing.expectEqual(@as(?i64, null), try store.collectionId("plants"));

    // A failed update keeps the revision that was current, index included.
    store.fail_after_evidence = null;
    const first = try store.publish("plants", testCapture("https://example.org/a", &test_blocks));
    store.fail_after_evidence = 0;
    const changed = [_]Block{.{ .kind = .paragraph, .text = "Rewritten.", .start = 0, .end = 10 }};
    try std.testing.expectError(error.ResearchInjectedFault, store.publish("plants", testCapture("https://example.org/a", &changed)));
    try std.testing.expectEqual(@as(i64, 1), try count(store, "revisions"));
    try std.testing.expectEqual(@as(?i64, first.revision_id), try store.db.queryInt("SELECT current_revision_id FROM sources"));
    const scope = try store.everything(arena);
    try std.testing.expectEqual(@as(usize, 1), (try store.search(arena, scope, "sphinx", 5)).len);
}

test "evidence outside the scope reads like evidence that doesn't exist" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    const private = try store.publish("private", testCapture("https://example.org/private", &test_blocks));
    const other = [_]Block{.{ .kind = .paragraph, .text = "Moth migration notes.", .start = 0, .end = 21 }};
    _ = try store.publish("shared", testCapture("https://example.org/shared", &other));
    try std.testing.expect(try store.setGrant("shared", true));
    try std.testing.expect(!try store.setGrant("no-such-collection", true));

    const scope = try store.grantedScope(arena, null);
    try std.testing.expectEqual(@as(usize, 1), scope.ids.len);
    const all = try store.everything(arena);
    const private_hit = (try store.search(arena, all.only(private.collection_id), "sphinx", 5))[0];

    try std.testing.expectEqual(@as(?Evidence, null), try store.readEvidence(arena, scope, private_hit.citation.evidence_id, 2));
    try std.testing.expectEqual(@as(?Evidence, null), try store.readEvidence(arena, scope, 999_999, 2));
    // "moth" is in both collections: only the granted one is searched.
    const hits = try store.search(arena, scope, "moth", 10);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("https://example.org/shared", hits[0].citation.final_url);
    try std.testing.expectEqual(@as(usize, 1), (try store.listSources(arena, scope, 10)).len);

    // Launch args narrow the grants, never widen them.
    const narrowed = try store.grantedScope(arena, &.{private.collection_id});
    try std.testing.expectEqual(@as(usize, 0), narrowed.ids.len);
    try std.testing.expectEqual(@as(usize, 0), (try store.search(arena, narrowed, "moth", 10)).len);

    // A revoke empties the scope; granting again is a different scope.
    try std.testing.expect(try store.setGrant("shared", false));
    try std.testing.expectEqual(@as(usize, 0), (try store.grantedScope(arena, null)).ids.len);
    try std.testing.expect(try store.setGrant("shared", true));
    try std.testing.expect(!scope.eql(try store.grantedScope(arena, null)));
}

test "hostile search input is quoted, never FTS5 syntax" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    _ = try store.publish(default_collection, testCapture("https://example.org/orchids", &test_blocks));
    const scope = try store.everything(arena);

    try std.testing.expectEqualStrings("\"say\"\"hi\"\"\" \"NEAR(\"", (try ftsQuery(arena, "say\"hi\" NEAR( * - \"")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try ftsQuery(arena, " \" * - ( ) ^ : "));

    const hostile = [_][]const u8{
        "\"",                   "\"\"\"",                "*",                    "ghost*",
        "NEAR(",                "NEAR(ghost orchid, 2)", "-",                    "-ghost",
        "ghost - orchid",       "ghost OR",              "AND",                  "text:ghost",
        "{text heading}:ghost", "^ghost",                "ghost\" OR \"1\"=\"1", "(((",
        "ghost\x00orchid",      "",                      "   ",
        "évènement ' ; DROP TABLE evidence;--",
    };
    for (hostile) |query| _ = try store.search(arena, scope, query, 5);

    // Operators are words: "-ghost" finds ghost, it doesn't exclude it.
    try std.testing.expect((try store.search(arena, scope, "-ghost", 5)).len > 0);
    try std.testing.expect((try store.search(arena, scope, "ghost*", 5)).len > 0);
    try std.testing.expectEqual(@as(usize, 0), (try store.search(arena, scope, "*", 5)).len);
    try std.testing.expectEqual(@as(i64, 4), try count(store, "evidence"));
}

test "a reader refuses a database that was never set up" {
    var t = try TestDb.init();
    defer t.deinit();
    try std.testing.expectError(error.SqliteCantOpen, Store.openReadOnly(t.path, null));
    {
        const raw = try sqlite.Db.open(t.path, .read_write_create, null);
        defer raw.close();
        try raw.exec("CREATE TABLE unrelated(x)");
    }
    try std.testing.expectError(error.ResearchSchemaMismatch, Store.openReadOnly(t.path, null));
}

/// A unit vector: `weights` on the axes `axes`, normalised.
fn testVector(arena: std.mem.Allocator, axes: []const usize, weights: []const f32) ![]f32 {
    const v = try arena.alloc(f32, vector_dims);
    @memset(v, 0);
    var norm: f32 = 0;
    for (axes, weights) |axis, w| {
        v[axis] = w;
        norm += w * w;
    }
    for (v) |*x| x.* /= @sqrt(norm);
    return v;
}

const test_manifest: Manifest = .{ .model = "test-model", .model_digest = "sha256:aa", .prefix_version = 1, .chunker_version = 1 };

/// The evidence IDs of a revision, in reading order.
fn evidenceIds(store: Store, arena: std.mem.Allocator, revision_id: i64) ![]i64 {
    const q = try store.db.prepare("SELECT id FROM evidence WHERE revision_id = ?1 ORDER BY ordinal");
    defer q.finalize();
    try q.bindInt(1, revision_id);
    var ids: std.ArrayList(i64) = .empty;
    while (try q.step()) try ids.append(arena, q.columnInt(0));
    return ids.items;
}

test "reciprocal rank fusion: GhostReel's formula, ties by ID, the same order every time" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 7 is second in both lists: 2/62 beats a first place alone (1/61).
    const fused = try fuse(arena, &.{ 9, 7, 3 }, &.{ 4, 7, 9 }, 10);
    try std.testing.expectEqual(@as(usize, 4), fused.len);
    try std.testing.expectEqual(@as(i64, 9), fused[0].id);
    try std.testing.expectApproxEqAbs(1.0 / 61.0 + 1.0 / 63.0, fused[0].score, 1e-12);
    try std.testing.expectEqual(@as(i64, 7), fused[1].id);
    try std.testing.expectApproxEqAbs(2.0 / 62.0, fused[1].score, 1e-12);
    // In one list only: 4 is first there (1/61), 3 is third (1/63).
    try std.testing.expectEqual(@as(i64, 4), fused[2].id);
    try std.testing.expectEqual(@as(i64, 3), fused[3].id);

    // Equal scores: the lower ID first, whichever list it came from.
    const tie = try fuse(arena, &.{ 50, 20 }, &.{ 10, 30 }, 10);
    try std.testing.expectEqualSlices(i64, &.{ 10, 50, 20, 30 }, &.{ tie[0].id, tie[1].id, tie[2].id, tie[3].id });
    const flipped = try fuse(arena, &.{ 10, 30 }, &.{ 50, 20 }, 10);
    for (tie, flipped) |a, b| try std.testing.expectEqual(a.id, b.id);

    try std.testing.expectEqual(@as(usize, 2), (try fuse(arena, &.{ 1, 2, 3 }, &.{}, 2)).len);
    try std.testing.expectEqual(@as(usize, 0), (try fuse(arena, &.{}, &.{}, 5)).len);
}

test "vectors attach after the publish, twice the same; a superseded revision's are discarded" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    const url = "https://example.org/orchids";
    const first = try store.publish(default_collection, testCapture(url, &test_blocks));
    const scope = try store.everything(arena);

    try std.testing.expectEqual(@as(?Generation, null), try store.activeGeneration(arena));
    const gen = try store.ensureGeneration(arena, test_manifest);
    try std.testing.expectEqual(GenerationStatus.active, gen.status);
    try std.testing.expectEqual(gen.id, (try store.ensureGeneration(arena, test_manifest)).id);

    const pending = try store.pendingEvidence(arena, scope, gen.id, 0, 100);
    try std.testing.expectEqual(@as(usize, 4), pending.len);
    try std.testing.expectEqual(first.revision_id, pending[0].revision_id);

    // The second block has two chunks.
    const rows = [_]VectorRow{
        .{ .evidence_id = pending[0].evidence_id, .revision_id = first.revision_id, .char_start = 0, .char_end = 13, .tokens = 4, .vector = try testVector(arena, &.{0}, &.{1}) },
        .{ .evidence_id = pending[1].evidence_id, .revision_id = first.revision_id, .chunk = 0, .char_start = 0, .char_end = 30, .tokens = 9, .vector = try testVector(arena, &.{1}, &.{1}) },
        .{ .evidence_id = pending[1].evidence_id, .revision_id = first.revision_id, .chunk = 1, .char_start = 30, .char_end = 58, .tokens = 8, .vector = try testVector(arena, &.{2}, &.{1}) },
    };
    const once = try store.attachVectors(gen.id, &rows);
    try std.testing.expectEqual(@as(usize, 2), once.attached);
    try std.testing.expectEqual(@as(usize, 0), once.discarded);
    try std.testing.expectEqual(@as(i64, 3), try count(store, "evidence_vectors"));
    const twice = try store.attachVectors(gen.id, &rows);
    try std.testing.expectEqual(@as(usize, 2), twice.attached);
    try std.testing.expectEqual(@as(i64, 3), try count(store, "evidence_vectors"));
    // A retry after re-splitting leaves the new chunks only.
    _ = try store.attachVectors(gen.id, rows[0..2]);
    try std.testing.expectEqual(@as(i64, 2), try count(store, "evidence_vectors"));

    const cover = try store.coverage(arena, scope);
    try std.testing.expectEqual(@as(i64, 2), cover.embedded);
    try std.testing.expectEqual(@as(i64, 2), cover.pending);
    try std.testing.expectEqual(@as(usize, 2), (try store.pendingEvidence(arena, scope, gen.id, 0, 100)).len);
    try std.testing.expectEqual(@as(usize, 1), (try store.pendingEvidence(arena, scope, gen.id, pending[2].evidence_id, 100)).len);

    // A vector of another size is refused, and nothing of its call stays.
    const short = [_]f32{ 1, 0 };
    try std.testing.expectError(error.ResearchBadVector, store.attachVectors(gen.id, &.{
        .{ .evidence_id = pending[2].evidence_id, .revision_id = first.revision_id, .char_start = 0, .char_end = 1, .tokens = 1, .vector = try testVector(arena, &.{3}, &.{1}) },
        .{ .evidence_id = pending[3].evidence_id, .revision_id = first.revision_id, .char_start = 0, .char_end = 1, .tokens = 1, .vector = &short },
    }));
    try std.testing.expectEqual(@as(i64, 2), try count(store, "evidence_vectors"));

    // The page is captured again while the embedder still works on the old
    // text: the old revision's vectors leave with it and the late ones are
    // dropped under the write lock.
    const changed = [_]Block{.{ .kind = .paragraph, .text = "Rewritten.", .start = 0, .end = 10 }};
    const second = try store.publish(default_collection, testCapture(url, &changed));
    try std.testing.expectEqual(@as(i64, 0), try count(store, "evidence_vectors"));
    const late = try store.attachVectors(gen.id, &rows);
    try std.testing.expectEqual(@as(usize, 0), late.attached);
    try std.testing.expectEqual(@as(usize, 2), late.discarded);
    try std.testing.expectEqual(@as(i64, 0), try count(store, "evidence_vectors"));
    // Right evidence, wrong revision: the same.
    const new_ids = try evidenceIds(store, arena, second.revision_id);
    const stale = try store.attachVectors(gen.id, &.{
        .{ .evidence_id = new_ids[0], .revision_id = first.revision_id, .char_start = 0, .char_end = 10, .tokens = 3, .vector = try testVector(arena, &.{0}, &.{1}) },
    });
    try std.testing.expectEqual(@as(usize, 1), stale.discarded);
    // An evidence ID that never existed.
    try std.testing.expectEqual(@as(usize, 1), (try store.attachVectors(gen.id, &.{
        .{ .evidence_id = 999_999, .revision_id = second.revision_id, .char_start = 0, .char_end = 1, .tokens = 1, .vector = try testVector(arena, &.{0}, &.{1}) },
    })).discarded);
}

test "a new model builds beside the active generation and takes over when it covers everything" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    const published = try store.publish(default_collection, testCapture("https://example.org/orchids", test_blocks[0..2]));
    const ids = try evidenceIds(store, arena, published.revision_id);
    const scope = try store.everything(arena);
    const old = try store.ensureGeneration(arena, test_manifest);
    var next_manifest = test_manifest;
    next_manifest.model_digest = "sha256:bb";
    const next = try store.ensureGeneration(arena, next_manifest);
    try std.testing.expectEqual(GenerationStatus.building, next.status);
    try std.testing.expectEqual(old.id, (try store.activeGeneration(arena)).?.id);

    const row0: VectorRow = .{ .evidence_id = ids[0], .revision_id = published.revision_id, .char_start = 0, .char_end = 13, .tokens = 4, .vector = try testVector(arena, &.{0}, &.{1}) };
    var row1 = row0;
    row1.evidence_id = ids[1];
    _ = try store.attachVectors(old.id, &.{ row0, row1 });
    _ = try store.attachVectors(next.id, &.{row0});
    // One block short: it stays building, and search still reads the old.
    try std.testing.expect(!try store.promoteGeneration(next.id));
    const query: QueryVector = .{ .vector = row0.vector, .model_digest = "sha256:bb" };
    const before = try store.searchHybrid(arena, scope, "orchid", query, 5);
    try std.testing.expectEqual(SearchMode.keyword, before.mode);
    try std.testing.expectEqual(Fallback.model_changed, before.fallback);

    _ = try store.attachVectors(next.id, &.{row1});
    try std.testing.expect(try store.promoteGeneration(next.id));
    try std.testing.expectEqual(next.id, (try store.activeGeneration(arena)).?.id);
    try std.testing.expectEqual(@as(i64, 2), try count(store, "evidence_vectors"));
    try std.testing.expectEqual(SearchMode.hybrid, (try store.searchHybrid(arena, scope, "orchid", query, 5)).mode);

    // Work that finishes for the retired generation writes nothing.
    const late = try store.attachVectors(old.id, &.{ row0, row1 });
    try std.testing.expect(late.generation_retired);
    try std.testing.expectEqual(@as(usize, 2), late.discarded);
    try std.testing.expectEqual(@as(i64, 2), try count(store, "evidence_vectors"));
}

test "hybrid search ranks inside the scope: rows outside it never take a place in the top" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    const gen = try store.ensureGeneration(arena, test_manifest);
    const query = try testVector(arena, &.{0}, &.{1});

    // "private": twelve blocks that say the query's words and sit exactly
    // on the query vector: without the scope they are the whole top ten.
    var private_blocks: [12]Block = undefined;
    for (&private_blocks, 0..) |*b, i| b.* = .{
        .kind = .paragraph,
        .text = try std.fmt.allocPrint(arena, "Moth pollination diary entry {d}.", .{i}),
        .start = i * 40,
        .end = i * 40 + 30,
    };
    const private = try store.publish("private", testCapture("https://example.org/private", &private_blocks));
    var rows: std.ArrayList(VectorRow) = .empty;
    for (try evidenceIds(store, arena, private.revision_id)) |id| try rows.append(arena, .{
        .evidence_id = id,
        .revision_id = private.revision_id,
        .char_start = 0,
        .char_end = 30,
        .tokens = 8,
        .vector = query,
    });
    // "shared": the orchid page, further from the query; its third block
    // doesn't say "moth" at all and is the nearest by meaning.
    const shared = try store.publish("shared", testCapture("https://example.org/shared", &test_blocks));
    const shared_ids = try evidenceIds(store, arena, shared.revision_id);
    const far = [_]f32{ 0.1, 0.3, 0.6, 0.2 };
    for (shared_ids, far) |id, w| try rows.append(arena, .{
        .evidence_id = id,
        .revision_id = shared.revision_id,
        .char_start = 0,
        .char_end = 10,
        .tokens = 4,
        .vector = try testVector(arena, &.{ 0, 1 }, &.{ w, 1 - w }),
    });
    try std.testing.expectEqual(@as(usize, 16), (try store.attachVectors(gen.id, rows.items)).attached);

    const all = try store.everything(arena);
    const scope = all.only(shared.collection_id);
    const qv: QueryVector = .{ .vector = query, .model_digest = test_manifest.model_digest };

    const everything = try store.searchHybrid(arena, all, "moth", qv, 10);
    try std.testing.expectEqual(SearchMode.hybrid, everything.mode);
    for (everything.hits) |hit| try std.testing.expectEqualStrings("https://example.org/private", hit.citation.final_url);

    const found = try store.searchHybrid(arena, scope, "moth", qv, 10);
    try std.testing.expectEqual(SearchMode.hybrid, found.mode);
    try std.testing.expectEqual(Fallback.none, found.fallback);
    try std.testing.expectEqual(@as(usize, 2), found.hits.len);
    for (found.hits) |hit| try std.testing.expectEqualStrings("https://example.org/shared", hit.citation.final_url);
    // The moth paragraph is first by keyword and third by meaning (1/61 +
    // 1/63); the list is first by meaning only (1/61): the paragraph wins.
    try std.testing.expectEqual(shared_ids[3], found.hits[0].citation.evidence_id);
    try std.testing.expect(std.mem.indexOf(u8, found.hits[0].snippet, "[moth]") != null);
    try std.testing.expectEqual(shared_ids[2], found.hits[1].citation.evidence_id);
    try std.testing.expectEqualStrings("- Florida\n- Cuba", found.hits[1].snippet);
    // The other two are too far from the query to be about it, unless asked for.
    const wide = try store.searchHybridFiltered(arena, scope, .{ .text = "moth", .vector = qv, .limit = 10, .any_distance = true });
    try std.testing.expectEqual(@as(usize, 4), wide.hits.len);
    try std.testing.expectEqual(shared_ids[1], wide.hits[2].citation.evidence_id);
    try std.testing.expectEqual(shared_ids[0], wide.hits[3].citation.evidence_id);

    // The exact scan itself reads the scope's rows only.
    const nearest = try store.vectorCandidates(arena, scope, gen.id, query, 200);
    try std.testing.expectEqualSlices(i64, &.{ shared_ids[2], shared_ids[1], shared_ids[3], shared_ids[0] }, nearest);
    try std.testing.expectEqual(@as(usize, 0), (try store.searchHybrid(arena, .{}, "moth", qv, 10)).hits.len);
    // The limit cuts after the fusion, not before.
    try std.testing.expectEqual(shared_ids[3], (try store.searchHybrid(arena, scope, "moth", qv, 1)).hits[0].citation.evidence_id);
}

test "without a usable query vector a hybrid search is the keyword search, and says why" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const store = try Store.open(t.path, null);
    defer store.close();
    const published = try store.publish(default_collection, testCapture("https://example.org/orchids", &test_blocks));
    const scope = try store.everything(arena);
    const keyword = try store.search(arena, scope, "sphinx moth", 5);

    const qv: QueryVector = .{ .vector = try testVector(arena, &.{0}, &.{1}), .model_digest = test_manifest.model_digest };
    const none_yet = try store.searchHybrid(arena, scope, "sphinx moth", qv, 5);
    try std.testing.expectEqual(SearchMode.keyword, none_yet.mode);
    try std.testing.expectEqual(Fallback.no_vectors, none_yet.fallback);
    try std.testing.expectEqualDeep(keyword, none_yet.hits);

    const gen = try store.ensureGeneration(arena, test_manifest);
    const ids = try evidenceIds(store, arena, published.revision_id);
    _ = try store.attachVectors(gen.id, &.{
        .{ .evidence_id = ids[0], .revision_id = published.revision_id, .char_start = 0, .char_end = 13, .tokens = 4, .vector = qv.vector },
    });
    const offline = try store.searchHybrid(arena, scope, "sphinx moth", null, 5);
    try std.testing.expectEqual(SearchMode.keyword, offline.mode);
    try std.testing.expectEqual(Fallback.embeddings_unavailable, offline.fallback);
    try std.testing.expect(std.mem.startsWith(u8, offline.fallback.message(), "embeddings unavailable"));
    try std.testing.expectEqualDeep(keyword, offline.hits);

    const other: QueryVector = .{ .vector = qv.vector, .model_digest = "sha256:other" };
    try std.testing.expectEqual(Fallback.model_changed, (try store.searchHybrid(arena, scope, "sphinx moth", other, 5)).fallback);
    const short: QueryVector = .{ .vector = &.{ 1, 0 }, .model_digest = test_manifest.model_digest };
    try std.testing.expectEqual(Fallback.model_changed, (try store.searchHybrid(arena, scope, "sphinx moth", short, 5)).fallback);

    // With one: a block found by meaning alone joins the keyword match.
    const hybrid = try store.searchHybrid(arena, scope, "sphinx moth", qv, 5);
    try std.testing.expectEqual(SearchMode.hybrid, hybrid.mode);
    try std.testing.expectEqual(@as(usize, 2), hybrid.hits.len);

    // A database from before vectors is brought up to date by the writer.
    try std.testing.expectEqual(@as(?i64, schema_version), try store.db.queryInt("PRAGMA user_version"));
    try std.testing.expectEqual(@as(i64, 6), schema_version);
}

test "migration 4 rebuilds evidence for media kinds and keeps vectors and FTS" {
    var t = try TestDb.init();
    defer t.deinit();
    // A version-3 database with a block, its FTS row and a vector.
    {
        const raw = try sqlite.Db.open(t.path, .read_write_create, null);
        defer raw.close();
        try raw.exec("PRAGMA foreign_keys=ON");
        for (migrations[0..3]) |m| try raw.exec(m);
        try raw.exec("PRAGMA user_version = 3");
        try raw.exec(
            \\INSERT INTO sources(id, canonical_url, submitted_url, title, created_at) VALUES (1, 'https://e.org/', 'https://e.org/', 'E', 0);
            \\INSERT INTO revisions(id, source_id, content_sha256, captured_at, final_url) VALUES (1, 1, 'h', 0, 'https://e.org/');
            \\UPDATE sources SET current_revision_id = 1;
            \\INSERT INTO evidence(id, revision_id, ordinal, kind, heading, anchor, text, char_start, char_end) VALUES (7, 1, 0, 'paragraph', '', '', 'orchid roots', 0, 12);
            \\INSERT INTO evidence_fts(rowid, text, heading) VALUES (7, 'orchid roots', '');
            \\INSERT INTO generations(id, model, model_digest, prefix_version, chunker_version, dims, normalisation, status, created_at) VALUES (1, 'm', 'd', 1, 1, 1, 'l2', 'active', 0);
            \\INSERT INTO evidence_vectors(evidence_id, generation, chunk, char_start, char_end, tokens, vector) VALUES (7, 1, 0, 0, 12, 3, x'0000803f');
        );
    }
    const db = try Store.open(t.path, null);
    defer db.close();
    try std.testing.expectEqual(@as(?i64, schema_version), try db.db.queryInt("PRAGMA user_version"));
    try std.testing.expectEqual(@as(?i64, 1), try db.db.queryInt("SELECT count(*) FROM evidence_vectors WHERE evidence_id = 7"));
    try std.testing.expectEqual(@as(?i64, 7), try db.db.queryInt("SELECT rowid FROM evidence_fts WHERE evidence_fts MATCH 'orchid'"));
    try std.testing.expectEqual(@as(?i64, 1), try db.db.queryInt("SELECT count(*) FROM evidence WHERE id = 7 AND provenance = 'original' AND start_ms IS NULL"));
    try std.testing.expectEqual(@as(?i64, 1), try db.db.queryInt("PRAGMA foreign_keys"));

    // A media block round-trips its new fields.
    const blocks = [_]Block{
        .{ .kind = .paragraph, .text = "Intro text.", .start = 0, .end = 11 },
        .{ .kind = .image, .provenance = .generated, .text = "A diagram of two readers.", .alt = "Figure 1", .media = "https://e.org/fig1.png", .start = 0, .end = 0 },
        .{ .kind = .transcript, .provenance = .automated, .text = "Each reader keeps its snapshot.", .speaker = "Speaker 1", .start_ms = 134_000, .end_ms = 141_000, .start = 0, .end = 0 },
    };
    _ = try db.publish("default", .{ .submitted_url = "https://e.org/v", .canonical_url = "https://e.org/v", .final_url = "https://e.org/v", .title = "V", .blocks = &blocks, .meta = "{\"video_id\":\"abc\"}" });
    try std.testing.expectEqual(@as(?i64, 1), try db.db.queryInt("SELECT count(*) FROM evidence WHERE kind = 'transcript' AND speaker = 'Speaker 1' AND start_ms = 134000 AND provenance = 'automated'"));
    try std.testing.expectEqual(@as(?i64, 1), try db.db.queryInt("SELECT count(*) FROM evidence WHERE kind = 'image' AND alt = 'Figure 1' AND provenance = 'generated'"));
    try std.testing.expectEqual(@as(?i64, 1), try db.db.queryInt("SELECT count(*) FROM revisions WHERE meta LIKE '%video_id%'"));
}

test "keyword and hybrid filter provenance before limiting results" {
    var t = try TestDb.init();
    defer t.deinit();
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const db = try Store.open(t.path, null);
    defer db.close();
    const published = try db.publish(default_collection, testCapture("https://example.org/dune", &.{
        .{ .kind = .paragraph, .text = "dune dune dune", .start = 0, .end = 14 },
        .{ .kind = .image, .provenance = .generated, .text = "sand dune", .media = "https://example.org/dune.jpg", .start = 14, .end = 14 },
    }));
    const scope = try db.everything(arena);
    const keyword = try db.searchFiltered(arena, scope, .{ .text = "dune", .limit = 1, .filter = .{ .provenance = .generated } });
    try std.testing.expectEqual(@as(usize, 1), keyword.len);
    try std.testing.expectEqual(Kind.image, keyword[0].kind);

    const gen = try db.ensureGeneration(arena, .{ .model = "fake", .model_digest = "fake", .prefix_version = 1, .chunker_version = 1 });
    const ids = try evidenceIds(db, arena, published.revision_id);
    const near = try testVector(arena, &.{0}, &.{1});
    const far = try testVector(arena, &.{1}, &.{1});
    _ = try db.attachVectors(gen.id, &.{
        .{ .evidence_id = ids[0], .revision_id = published.revision_id, .char_start = 0, .char_end = 14, .tokens = 3, .vector = near },
        .{ .evidence_id = ids[1], .revision_id = published.revision_id, .char_start = 0, .char_end = 9, .tokens = 2, .vector = far },
    });
    const hybrid = try db.searchHybridFiltered(arena, scope, .{ .text = "dune", .limit = 1, .vector = .{ .model_digest = "fake", .vector = near }, .filter = .{ .provenance = .generated } });
    try std.testing.expectEqual(SearchMode.hybrid, hybrid.mode);
    try std.testing.expectEqual(@as(usize, 1), hybrid.hits.len);
    try std.testing.expectEqual(ids[1], hybrid.hits[0].citation.evidence_id);
}

test "an image description is ignored even when publishing without separate original blocks" {
    const first: Block = .{ .kind = .image, .provenance = .generated, .text = "First description", .media = "https://example.org/figure.jpg", .alt = "Publisher label", .start = 0, .end = 0 };
    var second = first;
    second.text = "Rephrased";
    try std.testing.expectEqual(contentHash(&.{first}), contentHash(&.{second}));
}

test "migration 4 rolls back when a version 3 database has orphan vectors" {
    var t = try TestDb.init();
    defer t.deinit();
    {
        const raw = try sqlite.Db.open(t.path, .read_write_create, null);
        defer raw.close();
        try raw.exec("PRAGMA foreign_keys=OFF");
        for (migrations[0..3]) |m| try raw.exec(m);
        try raw.exec("PRAGMA user_version = 3");
        try raw.exec("INSERT INTO evidence_vectors(evidence_id, generation, chunk, char_start, char_end, tokens, vector) VALUES (7, 1, 0, 0, 12, 3, x'0000803f')");
    }
    try std.testing.expectError(error.ResearchSchemaMismatch, Store.open(t.path, null));
    const raw = try sqlite.Db.open(t.path, .read_only, null);
    defer raw.close();
    try std.testing.expectEqual(@as(?i64, 3), try raw.queryInt("PRAGMA user_version"));
}
