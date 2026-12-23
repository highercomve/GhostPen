//! Research's evidence store: reading. Keyword search (BM25), hybrid search
//! (an exact cosine scan fused with BM25 by reciprocal rank), one evidence
//! block with its neighbours, and the list of sources. Every query filters
//! on the caller's scope inside the SQL.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("research_types.zig");
const vectors = @import("research_vectors.zig");
const Error = types.Error;
const Scope = types.Scope;
const Hit = types.Hit;
const Neighbour = types.Neighbour;
const Evidence = types.Evidence;
const Source = types.Source;
const Fallback = types.Fallback;
const Search = types.Search;
const Fused = types.Fused;
const Filter = types.Filter;
const Query = types.Query;
const scopeJson = types.scopeJson;

/// Terms kept from one search query.
const max_query_terms = 32;
/// The start of a block's text shown for a result found by meaning only.
const plain_snippet_chars = 240;

/// A source in one of the scope's collections (`?2`, a JSON array).
const in_scope =
    \\EXISTS (SELECT 1 FROM memberships m
    \\        WHERE m.source_id = s.id
    \\          AND m.collection_id IN (SELECT value FROM json_each(?2)))
;

/// The matched words of a keyword query's row; `?5` chooses the markers.
const snippet_column =
    "snippet(evidence_fts, 0, CASE WHEN ?5 THEN char(57344) ELSE '[' END, CASE WHEN ?5 THEN char(57345) ELSE ']' END, ' ... ', 32)";

/// What both keyword queries end with: `?1` the words, `?2` the scope,
/// `?3` the limit, `?4` the kinds, `?6` the provenance (`bindKeyword`).
const keyword_where =
    \\WHERE evidence_fts MATCH ?1
    \\  AND (length(?4) = 0 OR e.kind IN (SELECT value FROM json_each(nullif(?4, ''))))
    \\  AND (?6 = '' OR e.provenance = ?6)
    \\  AND (?7 = 0 OR s.id = ?7)
    \\  AND (length(?8) = 0 OR s.id IN (SELECT value FROM json_each(nullif(?8, ''))))
    \\  AND
++ " " ++ in_scope ++
    \\
    \\ORDER BY bm25(evidence_fts), e.id
    \\LIMIT ?3
;

const KeywordBind = struct { match: []const u8, limit: usize, filter: Filter };

fn bindKeyword(q: sqlite.Stmt, arena: std.mem.Allocator, scope: Scope, bind: KeywordBind) Error!void {
    try q.bindText(1, bind.match);
    try q.bindText(2, try scopeJson(arena, scope));
    try q.bindInt(3, @intCast(bind.limit));
    try q.bindText(4, bind.filter.kinds_json orelse "");
    try q.bindInt(5, @intFromBool(bind.filter.desktop_markers));
    try q.bindText(6, if (bind.filter.provenance) |p| @tagName(p) else "");
    try q.bindInt(7, bind.filter.source_id orelse 0);
    try q.bindText(8, bind.filter.sources_json orelse "");
}

/// A cited row as a search result, its snippet read from `snippet_col`.
fn hitFromRow(arena: std.mem.Allocator, q: sqlite.Stmt, snippet: []const u8) Error!Hit {
    const cited = try types.readCited(arena, q);
    var hit: Hit = .{ .citation = cited.citation, .ordinal = cited.ordinal, .kind = cited.citation.kind, .snippet = snippet };
    types.mediaFromCitation(&hit);
    return hit;
}

/// Keyword search over the current revision of every source in `scope`,
/// best match first (BM25, then the evidence ID). The scope is part of
/// the query: rows outside it are never ranked into the limit.
pub fn keyword(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, query: Query) Error![]Hit {
    if (scope.ids.len == 0) return &.{};
    const match = (try matchFor(arena, query)) orelse return &.{};
    const q = try db.prepare("SELECT " ++ types.cited_columns ++ ", " ++ snippet_column ++
        \\
        \\FROM evidence_fts
        \\JOIN evidence e ON e.id = evidence_fts.rowid
        \\JOIN revisions r ON r.id = e.revision_id
        \\JOIN sources s ON s.id = r.source_id AND s.current_revision_id = r.id
        \\
    ++ keyword_where);
    defer q.finalize();
    try bindKeyword(q, arena, scope, .{ .match = match, .limit = std.math.clamp(query.limit, 1, types.max_search_limit), .filter = query.filter });
    var out: std.ArrayList(Hit) = .empty;
    while (try q.step())
        try out.append(arena, try hitFromRow(arena, q, try arena.dupe(u8, q.columnText(types.cited_columns_len))));
    return out.items;
}

/// Search by keyword and, with a query vector of the active
/// generation's model, by meaning too: the best `hybrid_candidates` of
/// BM25 and of exact cosine, each taken from the scope's current
/// revisions only, fused by reciprocal rank (ties by evidence ID), less
/// what only meaning found and is too far from the query (`min_cosine`).
/// Without a usable vector it is `keyword`, and `fallback` says why.
pub fn hybrid(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, query: Query) Error!Search {
    var fallback: Fallback = .embeddings_unavailable;
    const generation: ?i64 = blk: {
        const active = (try vectors.activeGeneration(db, arena)) orelse {
            fallback = .no_vectors;
            break :blk null;
        };
        const qv = query.vector orelse break :blk null;
        if (!std.mem.eql(u8, qv.model_digest, active.manifest.model_digest) or qv.vector.len != active.manifest.dims) {
            fallback = .model_changed;
            break :blk null;
        }
        break :blk active.id;
    };
    const gen = generation orelse
        return .{ .hits = try keyword(db, arena, scope, query), .mode = .keyword, .fallback = fallback };
    if (scope.ids.len == 0) return .{ .hits = &.{}, .mode = .hybrid };

    const by_keyword = try keywordCandidates(db, arena, scope, query);
    const by_meaning = try nearestBlocks(db, arena, scope, .{
        .generation_id = gen,
        .vector = query.vector.?.vector,
        .n = types.hybrid_candidates,
        .filter = query.filter,
    });
    const keyword_ids = try arena.alloc(i64, by_keyword.len);
    for (by_keyword, keyword_ids) |k, *id| id.* = k.id;
    const limit = std.math.clamp(query.limit, 1, types.max_search_limit);
    const fused = try fuse(arena, keyword_ids, try idsOf(arena, by_meaning), std.math.maxInt(usize));

    // Something is always nearest: a block without the query's words must
    // also be near enough to be about it.
    var close: std.AutoHashMapUnmanaged(i64, void) = .empty;
    for (keyword_ids) |id| try close.put(arena, id, {});
    for (by_meaning) |b| {
        const least = @max(types.min_cosine, by_meaning[0].score * types.min_cosine_share);
        if (query.any_distance or b.score >= least) try close.put(arena, b.id, {});
    }

    var hits: std.ArrayList(Hit) = .empty;
    for (fused) |f| {
        if (hits.items.len == limit) break;
        if (!close.contains(f.id)) continue;
        var hit = (try hitById(db, arena, scope, f.id)) orelse continue;
        for (by_keyword) |k| if (k.id == f.id) {
            hit.snippet = k.snippet;
        };
        try hits.append(arena, hit);
    }
    return .{ .hits = hits.items, .mode = .hybrid };
}

const KeywordCandidate = struct { id: i64, snippet: []const u8 };

/// The scope's best BM25 rows for `query`, best first.
fn keywordCandidates(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, query: Query) Error![]KeywordCandidate {
    const match = (try matchFor(arena, query)) orelse return &.{};
    const q = try db.prepare("SELECT e.id, " ++ snippet_column ++
        \\
        \\FROM evidence_fts
        \\JOIN evidence e ON e.id = evidence_fts.rowid
        \\JOIN sources s ON s.current_revision_id = e.revision_id
        \\
    ++ keyword_where);
    defer q.finalize();
    try bindKeyword(q, arena, scope, .{ .match = match, .limit = types.hybrid_candidates, .filter = query.filter });
    var out: std.ArrayList(KeywordCandidate) = .empty;
    while (try q.step()) try out.append(arena, .{ .id = q.columnInt(0), .snippet = try arena.dupe(u8, q.columnText(1)) });
    return out.items;
}

/// A scan for the blocks nearest to a vector.
pub const Nearest = struct {
    generation_id: i64,
    vector: []const f32,
    /// The most blocks wanted.
    n: usize,
    /// Its kinds and provenance narrow the scan.
    filter: Filter = .{},
};

/// The `n` blocks of the scope's current revisions nearest to the vector
/// in its generation, nearest first (ties by ID): an exact scan. The
/// query starts from the scope's sources, so only their vectors are
/// read. A block with several chunks counts by its nearest one.
pub fn vectorCandidates(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, nearest: Nearest) Error![]i64 {
    return idsOf(arena, try nearestBlocks(db, arena, scope, nearest));
}

fn idsOf(arena: std.mem.Allocator, scored: []const Fused) Error![]i64 {
    const ids = try arena.alloc(i64, scored.len);
    for (scored, ids) |s, *id| id.* = s.id;
    return ids;
}

/// `vectorCandidates` with each block's cosine as its score.
fn nearestBlocks(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, nearest: Nearest) Error![]const Fused {
    const query = nearest.vector;
    if (scope.ids.len == 0 or query.len == 0) return &.{};
    const q = try db.prepare(
        \\SELECT v.evidence_id, v.vector
        \\FROM sources s
        \\CROSS JOIN evidence e ON e.revision_id = s.current_revision_id
        \\CROSS JOIN evidence_vectors v ON v.evidence_id = e.id AND v.generation = ?1
        \\WHERE
    ++ " " ++ in_scope ++
        \\
        \\  AND (length(?3) = 0 OR e.kind IN (SELECT value FROM json_each(nullif(?3, ''))))
        \\  AND (?4 = '' OR e.provenance = ?4)
        \\  AND (?5 = 0 OR s.id = ?5)
        \\  AND (length(?6) = 0 OR s.id IN (SELECT value FROM json_each(nullif(?6, ''))))
        \\ORDER BY v.evidence_id, v.chunk
    );
    defer q.finalize();
    try q.bindInt(1, nearest.generation_id);
    try q.bindText(2, try scopeJson(arena, scope));
    try q.bindText(3, nearest.filter.kinds_json orelse "");
    try q.bindText(4, if (nearest.filter.provenance) |p| @tagName(p) else "");
    try q.bindInt(5, nearest.filter.source_id orelse 0);
    try q.bindText(6, nearest.filter.sources_json orelse "");

    const row = try arena.alloc(f32, query.len);
    var scored: std.ArrayList(Fused) = .empty;
    while (try q.step()) {
        const blob = q.columnBlob(1);
        if (blob.len != query.len * @sizeOf(f32)) continue;
        // The blob's address has no alignment: copied before it is read.
        @memcpy(std.mem.sliceAsBytes(row), blob);
        const score: f64 = dot(query, row);
        const id = q.columnInt(0);
        if (scored.items.len > 0 and scored.items[scored.items.len - 1].id == id) {
            const last = &scored.items[scored.items.len - 1];
            last.score = @max(last.score, score);
        } else try scored.append(arena, .{ .id = id, .score = score });
    }
    std.mem.sort(Fused, scored.items, {}, betterFused);
    return scored.items[0..@min(nearest.n, scored.items.len)];
}

/// One block as a search result, its snippet the start of its text;
/// null outside the scope or off a current revision.
fn hitById(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, evidence_id: i64) Error!?Hit {
    const q = try db.prepare("SELECT " ++ types.cited_columns ++
        \\, substr(e.text, 1, ?3), length(e.text) > ?3
        \\FROM evidence e
        \\JOIN revisions r ON r.id = e.revision_id
        \\JOIN sources s ON s.id = r.source_id AND s.current_revision_id = r.id
        \\WHERE e.id = ?1 AND
    ++ " " ++ in_scope);
    defer q.finalize();
    try q.bindInt(1, evidence_id);
    try q.bindText(2, try scopeJson(arena, scope));
    try q.bindInt(3, plain_snippet_chars);
    if (!try q.step()) return null;
    const start = types.cited_columns_len;
    return try hitFromRow(arena, q, try std.mem.concat(arena, u8, &.{ q.columnText(start), if (q.columnInt(start + 1) != 0) " ..." else "" }));
}

/// One evidence block with up to `context` blocks on each side. Null
/// when the ID doesn't exist and, the same, when its source is in no
/// collection of `scope`.
pub fn readEvidence(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, evidence_id: i64, context: usize) Error!?Evidence {
    if (scope.ids.len == 0) return null;
    const q = try db.prepare("SELECT " ++ types.cited_columns ++
        \\, e.text, e.char_start, e.char_end, r.captured_at, s.current_revision_id IS r.id
        \\FROM evidence e
        \\JOIN revisions r ON r.id = e.revision_id
        \\JOIN sources s ON s.id = r.source_id
        \\WHERE e.id = ?1 AND
    ++ " " ++ in_scope);
    defer q.finalize();
    try q.bindInt(1, evidence_id);
    try q.bindText(2, try scopeJson(arena, scope));
    if (!try q.step()) return null;
    const cited = try types.readCited(arena, q);
    const own = types.cited_columns_len;
    var found: Evidence = .{
        .citation = cited.citation,
        .ordinal = cited.ordinal,
        .kind = cited.citation.kind,
        .text = try arena.dupe(u8, q.columnText(own)),
        .char_start = q.columnInt(own + 1),
        .char_end = q.columnInt(own + 2),
        .captured_at = q.columnInt(own + 3),
        .current = q.columnInt(own + 4) != 0,
        .before = &.{},
        .after = &.{},
    };
    types.mediaFromCitation(&found);
    try readNeighbours(db, arena, &found, if (context == whole_source) types.max_source_blocks else @min(context, types.max_context));
    return found;
}

/// Pass as `context` to `readEvidence` for every block of the revision (up
/// to `types.max_source_blocks` on each side), for the desktop reader that
/// shows a whole source. The MCP keeps its small windows.
pub const whole_source = std.math.maxInt(usize);

/// Fill `found.before` and `.after`: up to `window` blocks on each side
/// in the same revision, in reading order.
fn readNeighbours(db: sqlite.Db, arena: std.mem.Allocator, found: *Evidence, window_blocks: usize) Error!void {
    const window: i64 = @intCast(window_blocks);
    if (window == 0) return;
    const near = try db.prepare(
        \\SELECT id, ordinal, kind, heading, text, provenance, start_ms, end_ms, speaker, media, alt FROM evidence
        \\WHERE revision_id = ?1 AND ordinal BETWEEN ?2 AND ?3 AND ordinal <> ?4
        \\ORDER BY ordinal
    );
    defer near.finalize();
    try near.bindInt(1, found.citation.revision_id);
    try near.bindInt(2, found.ordinal - window);
    try near.bindInt(3, found.ordinal + window);
    try near.bindInt(4, found.ordinal);
    var before: std.ArrayList(Neighbour) = .empty;
    var after: std.ArrayList(Neighbour) = .empty;
    while (try near.step()) {
        var n: Neighbour = .{
            .evidence_id = near.columnInt(0),
            .ordinal = near.columnInt(1),
            .kind = .parse(near.columnText(2)),
            .heading = try arena.dupe(u8, near.columnText(3)),
            .text = try arena.dupe(u8, near.columnText(4)),
        };
        try types.readMedia(arena, near, 5, &n);
        try (if (n.ordinal < found.ordinal) &before else &after).append(arena, n);
    }
    found.before = before.items;
    found.after = after.items;
}

/// The sources of `scope` with their current revision, newest capture
/// first.
pub fn listSources(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, limit: usize) Error![]Source {
    if (scope.ids.len == 0) return &.{};
    const q = try db.prepare(
        \\SELECT s.id, s.title, s.canonical_url, r.final_url, r.id, r.captured_at,
        \\       (SELECT count(*) FROM evidence e WHERE e.revision_id = r.id)
        \\FROM sources s JOIN revisions r ON r.id = s.current_revision_id
        \\WHERE EXISTS (SELECT 1 FROM memberships m
        \\              WHERE m.source_id = s.id
        \\                AND m.collection_id IN (SELECT value FROM json_each(?1)))
        \\ORDER BY r.captured_at DESC, s.id DESC
        \\LIMIT ?2
    );
    defer q.finalize();
    try q.bindText(1, try scopeJson(arena, scope));
    try q.bindInt(2, @intCast(std.math.clamp(limit, 1, types.max_sources)));
    var out: std.ArrayList(Source) = .empty;
    while (try q.step()) try out.append(arena, .{
        .source_id = q.columnInt(0),
        .title = try arena.dupe(u8, q.columnText(1)),
        .canonical_url = try arena.dupe(u8, q.columnText(2)),
        .final_url = try arena.dupe(u8, q.columnText(3)),
        .revision_id = q.columnInt(4),
        .captured_at = q.columnInt(5),
        .evidence_count = q.columnInt(6),
    });
    return out.items;
}

/// The dot product of two vectors of one length: the cosine, both being
/// L2-normalised.
pub fn dot(a: []const f32, b: []const f32) f32 {
    std.debug.assert(a.len == b.len);
    const lanes = 16;
    const V = @Vector(lanes, f32);
    var acc: V = @splat(0);
    var i: usize = 0;
    while (i + lanes <= a.len) : (i += lanes) {
        const x: V = a[i..][0..lanes].*;
        const y: V = b[i..][0..lanes].*;
        acc += x * y;
    }
    var sum: f32 = @reduce(.Add, acc);
    while (i < a.len) : (i += 1) sum += a[i] * b[i];
    return sum;
}

/// Higher score first; equal scores by the lower ID, so an order never
/// depends on how the rows happened to be read.
fn betterFused(_: void, a: Fused, b: Fused) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.id < b.id;
}

/// Reciprocal rank fusion of two rankings (best first, no ID twice in
/// one): each gives an ID `1 / (rrf_k + rank)`, rank counted from 1, and
/// the sums order the result, ties by ID. GhostReel's `search::search`.
pub fn fuse(arena: std.mem.Allocator, by_keyword: []const i64, by_meaning: []const i64, limit: usize) Error![]Fused {
    var scores: std.AutoArrayHashMapUnmanaged(i64, f64) = .empty;
    for ([_][]const i64{ by_keyword, by_meaning }) |ranking| {
        for (ranking, 0..) |id, rank| {
            const entry = try scores.getOrPutValue(arena, id, 0);
            entry.value_ptr.* += 1.0 / (types.rrf_k + @as(f64, @floatFromInt(rank)) + 1.0);
        }
    }
    const out = try arena.alloc(Fused, scores.count());
    for (out, scores.keys(), scores.values()) |*o, id, score| o.* = .{ .id = id, .score = score };
    std.mem.sort(Fused, out, {}, betterFused);
    return out[0..@min(limit, out.len)];
}

fn matchFor(arena: std.mem.Allocator, query: Query) Error!?[]const u8 {
    return if (query.any_word) anyWordQuery(arena, query.text) else ftsQuery(arena, query.text);
}

/// A question as an FTS5 query: its words of four letters or more (bytes),
/// any of them matching. Shorter ones are mostly "the", "how", "que".
fn anyWordQuery(arena: std.mem.Allocator, raw: []const u8) Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words: usize = 0;
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n\x0b\x0c.,;:!?()[]{}\"'/|");
    while (it.next()) |word| {
        if (word.len < 4 or words == max_query_terms) continue;
        const term = (try ftsQuery(arena, word)) orelse continue;
        if (words > 0) try out.appendSlice(arena, " OR ");
        try out.appendSlice(arena, term);
        words += 1;
    }
    return if (words == 0) null else out.items;
}

/// A user's words as an FTS5 query that cannot be a syntax error: every
/// term a quoted string (its own quotes doubled), all of them required.
/// FTS5's operators (`NEAR(`, `*`, `-`, `OR`, `col:`) are plain text inside
/// quotes. Null when no term holds a letter or digit: nothing to search.
pub fn ftsQuery(arena: std.mem.Allocator, raw: []const u8) Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var terms: usize = 0;
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n\x0b\x0c");
    while (it.next()) |term| {
        if (terms == max_query_terms) break;
        // A term of punctuation only has no token: quoted, it would be an
        // empty phrase.
        var searchable = false;
        for (term) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch >= 0x80) searchable = true;
        }
        if (!searchable) continue;
        if (terms > 0) try out.append(arena, ' ');
        try out.append(arena, '"');
        for (term) |ch| {
            if (ch < 0x20 or ch == 0x7f) continue;
            if (ch == '"') try out.append(arena, '"');
            try out.append(arena, ch);
        }
        try out.append(arena, '"');
        terms += 1;
    }
    return if (terms == 0) null else out.items;
}
