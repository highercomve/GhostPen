//! Research's evidence store: publishing a capture as a revision, in one
//! transaction, and reading back the sources whose images wait for a
//! description.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("research_types.zig");
const collections = @import("research_collections.zig");
const Error = types.Error;
const Block = types.Block;
const Capture = types.Capture;
const Published = types.Published;
const Scope = types.Scope;
const Provenance = types.Provenance;
const scopeJson = types.scopeJson;

/// Publish `capture` into `collection` (created when new): the revision,
/// its evidence, the FTS rows and the source's current-revision pointer
/// all commit together or not at all. Content identical to the current
/// revision adds no revision (only the membership, when missing).
/// `fail_after_evidence` (tests) fails it after that many evidence rows.
pub fn publish(db: sqlite.Db, fail_after_evidence: ?usize, collection: []const u8, capture: Capture) Error!Published {
    if (capture.blocks.len == 0) return error.ResearchEmptyCapture;
    var hash = contentHash(capture.original_blocks orelse capture.blocks);

    try db.begin(.immediate);
    errdefer db.rollback();

    const collection_id = try collections.ensureCollection(db, collection);
    const source = try sourceFor(db, capture);
    try addMembership(db, collection_id, source.id);

    var same_content = false;
    if (capture.reworded) {
        try readHash(db, source.current orelse return error.ResearchStaleCapture, &hash);
    } else if (source.current) |revision_id| {
        same_content = try hasContent(db, revision_id, &hash);
        // Publish enrichment as a revision so existing citations remain
        // stable and the normal transactional FTS/vector updates apply.
        if (same_content and !capture.renewed and !try hasNewDescriptions(db, revision_id, capture.blocks)) {
            try db.commit();
            return .{
                .source_id = source.id,
                .revision_id = revision_id,
                .collection_id = collection_id,
                .new_revision = false,
                .evidence_count = 0,
            };
        }
    }

    const revision_id = try insertRevision(db, source.id, &hash, capture);
    if (source.current) |old| try unindexRevision(db, old);
    try insertEvidence(db, .{
        .revision_id = revision_id,
        .described_in = if (same_content) source.current else null,
        .fail_after = fail_after_evidence,
    }, capture.blocks);
    try pointSource(db, source.id, revision_id, capture);
    try db.commit();
    return .{
        .source_id = source.id,
        .revision_id = revision_id,
        .collection_id = collection_id,
        .new_revision = true,
        .evidence_count = capture.blocks.len,
    };
}

const SourceRow = struct { id: i64, current: ?i64 };

/// The capture's source row (made when its canonical URL is new) and its
/// current revision. Refuses a capture made on another revision than that.
fn sourceFor(db: sqlite.Db, capture: Capture) Error!SourceRow {
    var source: SourceRow = .{ .id = 0, .current = null };
    {
        const find = try db.prepare("SELECT id, current_revision_id FROM sources WHERE canonical_url = ?1");
        defer find.finalize();
        try find.bindText(1, capture.canonical_url);
        if (try find.step()) {
            source.id = find.columnInt(0);
            if (!find.columnIsNull(1)) source.current = find.columnInt(1);
        }
    }
    if (capture.expected_revision != null and capture.expected_revision != source.current) return error.ResearchStaleCapture;
    if (source.id != 0) return source;
    const ins = try db.prepare(
        "INSERT INTO sources(canonical_url, submitted_url, title, created_at) VALUES (?1, ?2, ?3, unixepoch())",
    );
    defer ins.finalize();
    try ins.bindText(1, capture.canonical_url);
    try ins.bindText(2, capture.submitted_url);
    try ins.bindText(3, capture.title);
    try ins.run();
    source.id = db.lastInsertRowId();
    return source;
}

fn addMembership(db: sqlite.Db, collection_id: i64, source_id: i64) Error!void {
    const member = try db.prepare("INSERT OR IGNORE INTO memberships(collection_id, source_id) VALUES (?1, ?2)");
    defer member.finalize();
    try member.bindInt(1, collection_id);
    try member.bindInt(2, source_id);
    try member.run();
}

fn readHash(db: sqlite.Db, revision_id: i64, hash: *[64]u8) Error!void {
    const q = try db.prepare("SELECT content_sha256 FROM revisions WHERE id = ?1");
    defer q.finalize();
    try q.bindInt(1, revision_id);
    if (!try q.step() or q.columnText(0).len != hash.len) return error.ResearchStaleCapture;
    @memcpy(hash, q.columnText(0));
}

/// True when `revision_id` holds the content of `hash`.
fn hasContent(db: sqlite.Db, revision_id: i64, hash: []const u8) Error!bool {
    const same = try db.prepare("SELECT 1 FROM revisions WHERE id = ?1 AND content_sha256 = ?2");
    defer same.finalize();
    try same.bindInt(1, revision_id);
    try same.bindText(2, hash);
    return same.step();
}

fn insertRevision(db: sqlite.Db, source_id: i64, hash: []const u8, capture: Capture) Error!i64 {
    const ins = try db.prepare(
        "INSERT INTO revisions(source_id, content_sha256, captured_at, final_url, meta) VALUES (?1, ?2, unixepoch(), ?3, ?4)",
    );
    defer ins.finalize();
    try ins.bindInt(1, source_id);
    try ins.bindText(2, hash);
    try ins.bindText(3, capture.final_url);
    try ins.bindText(4, capture.meta);
    try ins.run();
    return db.lastInsertRowId();
}

/// Search reads current revisions only: the old one leaves the index (its
/// evidence rows stay, so citations made on it still read).
fn unindexRevision(db: sqlite.Db, old: i64) Error!void {
    const drop = try db.prepare(
        "INSERT INTO evidence_fts(evidence_fts, rowid, text, heading) " ++
            "SELECT 'delete', id, text, heading FROM evidence WHERE revision_id = ?1",
    );
    defer drop.finalize();
    try drop.bindInt(1, old);
    try drop.run();
    // Its vectors go with it: search never reads them again.
    const unvector = try db.prepare(
        "DELETE FROM evidence_vectors WHERE evidence_id IN (SELECT id FROM evidence WHERE revision_id = ?1)",
    );
    defer unvector.finalize();
    try unvector.bindInt(1, old);
    try unvector.run();
}

const EvidenceWrite = struct {
    revision_id: i64,
    /// The revision whose generated image descriptions carry over (the
    /// same content, described further); null = none.
    described_in: ?i64,
    /// Tests: fail after this many rows.
    fail_after: ?usize,
};

/// Write the blocks of a revision and index each.
fn insertEvidence(db: sqlite.Db, write: EvidenceWrite, blocks: []const Block) Error!void {
    const ins = try db.prepare(
        "INSERT INTO evidence(revision_id, ordinal, kind, heading, anchor, text, char_start, char_end, " ++
            "provenance, start_ms, end_ms, speaker, media, alt) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, coalesce((SELECT text FROM evidence WHERE revision_id = ?15 AND kind = 'image' " ++
            "AND ?3 = 'image' AND anchor = ?5 AND media = ?13 AND alt = ?14 AND provenance = 'generated' LIMIT 1), ?6), " ++
            "?7, ?8, CASE WHEN EXISTS(SELECT 1 FROM evidence WHERE revision_id = ?15 AND kind = 'image' AND ?3 = 'image' " ++
            "AND anchor = ?5 AND media = ?13 AND alt = ?14 AND provenance = 'generated') THEN 'generated' ELSE ?9 END, ?10, ?11, ?12, ?13, ?14)",
    );
    defer ins.finalize();
    const index = try db.prepare("INSERT INTO evidence_fts(rowid, text, heading) SELECT id, text, heading FROM evidence WHERE id = ?1");
    defer index.finalize();
    for (blocks, 0..) |block, ordinal| {
        if (write.fail_after) |n| if (ordinal >= n) return error.ResearchInjectedFault;
        try ins.bindInt(1, write.revision_id);
        try ins.bindInt(2, @intCast(ordinal));
        try ins.bindText(3, @tagName(block.kind));
        try ins.bindText(4, block.heading);
        try ins.bindText(5, block.anchor);
        try ins.bindText(6, block.text);
        try ins.bindInt(7, @intCast(block.start));
        try ins.bindInt(8, @intCast(block.end));
        try ins.bindText(9, @tagName(block.provenance));
        if (block.start_ms) |ms| try ins.bindInt(10, ms) else try ins.bindNull(10);
        if (block.end_ms) |ms| try ins.bindInt(11, ms) else try ins.bindNull(11);
        try ins.bindText(12, block.speaker);
        try ins.bindText(13, block.media);
        try ins.bindText(14, block.alt);
        if (write.described_in) |old| try ins.bindInt(15, old) else try ins.bindNull(15);
        try ins.run();
        try index.bindInt(1, db.lastInsertRowId());
        try index.run();
    }
}

fn pointSource(db: sqlite.Db, source_id: i64, revision_id: i64, capture: Capture) Error!void {
    const point = try db.prepare(
        "UPDATE sources SET current_revision_id = ?1, title = ?2, submitted_url = ?3 WHERE id = ?4",
    );
    defer point.finalize();
    try point.bindInt(1, revision_id);
    try point.bindText(2, capture.title);
    try point.bindText(3, capture.submitted_url);
    try point.bindInt(4, source_id);
    try point.run();
}

fn hasNewDescriptions(db: sqlite.Db, revision_id: i64, blocks: []const Block) Error!bool {
    const q = try db.prepare(
        "SELECT 1 FROM evidence WHERE revision_id = ?1 AND kind = 'image' AND provenance = 'generated' " ++
            "AND anchor = ?2 AND media = ?3 AND alt = ?4 LIMIT 1",
    );
    defer q.finalize();
    for (blocks) |block| {
        if (block.kind != .image or block.provenance != .generated) continue;
        try q.bindInt(1, revision_id);
        try q.bindText(2, block.anchor);
        try q.bindText(3, block.media);
        try q.bindText(4, block.alt);
        if (!try q.step()) return true;
        q.reset();
    }
    return false;
}

pub const ImageSource = struct { capture: Capture, collection: []const u8, legacy: bool, content_hash: []const u8, meta: []const u8 };

pub fn imageSources(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, source_id: ?i64) Error![]i64 {
    const q = try db.prepare(
        \\SELECT s.id FROM sources s JOIN revisions r ON r.id = s.current_revision_id
        \\WHERE (?2 IS NULL OR s.id = ?2) AND EXISTS (
        \\  SELECT 1 FROM memberships m WHERE m.source_id = s.id AND m.collection_id IN (SELECT value FROM json_each(?1))
        \\) AND EXISTS (
        \\  SELECT 1 FROM json_each(r.meta, '$.skipped_images') skip
        \\  WHERE json_extract(skip.value, '$.figure') <= 5 AND NOT EXISTS (
        \\    SELECT 1 FROM evidence e WHERE e.revision_id = r.id AND e.kind = 'image' AND e.provenance = 'generated'
        \\      AND e.anchor = 'figure-' || json_extract(skip.value, '$.figure')
        \\  )
        \\)
    );
    defer q.finalize();
    try q.bindText(1, try scopeJson(arena, scope));
    if (source_id) |id| try q.bindInt(2, id) else try q.bindNull(2);
    var out: std.ArrayList(i64) = .empty;
    while (try q.step()) try out.append(arena, q.columnInt(0));
    return out.items;
}

pub fn imageSource(db: sqlite.Db, arena: std.mem.Allocator, id: i64) Error!?ImageSource {
    const q = try db.prepare(
        \\SELECT s.submitted_url, s.canonical_url, s.title, r.final_url, r.id,
        \\       (SELECT c.name FROM memberships m JOIN collections c ON c.id = m.collection_id
        \\        WHERE m.source_id = s.id ORDER BY c.id LIMIT 1),
        \\       coalesce(json_extract(r.meta, '$.kept_missing_images'), 0), r.content_sha256, r.meta
        \\FROM sources s JOIN revisions r ON r.id = s.current_revision_id WHERE s.id = ?1
    );
    defer q.finalize();
    try q.bindInt(1, id);
    if (!try q.step() or q.columnIsNull(5)) return null;
    const rows = try db.prepare(
        \\SELECT kind, provenance, heading, anchor, text, char_start, char_end, media, alt, start_ms, end_ms, speaker
        \\FROM evidence WHERE revision_id = ?1 ORDER BY ordinal
    );
    defer rows.finalize();
    const revision = q.columnInt(4);
    try rows.bindInt(1, revision);
    var blocks: std.ArrayList(Block) = .empty;
    while (try rows.step()) try blocks.append(arena, .{
        .kind = .parse(rows.columnText(0)),
        .provenance = std.meta.stringToEnum(Provenance, rows.columnText(1)) orelse .original,
        .heading = try arena.dupe(u8, rows.columnText(2)),
        .anchor = try arena.dupe(u8, rows.columnText(3)),
        .text = try arena.dupe(u8, rows.columnText(4)),
        .start = @intCast(rows.columnInt(5)),
        .end = @intCast(rows.columnInt(6)),
        .media = try arena.dupe(u8, rows.columnText(7)),
        .alt = try arena.dupe(u8, rows.columnText(8)),
        .start_ms = if (rows.columnIsNull(9)) null else rows.columnInt(9),
        .end_ms = if (rows.columnIsNull(10)) null else rows.columnInt(10),
        .speaker = try arena.dupe(u8, rows.columnText(11)),
    });
    return .{
        .capture = .{
            .submitted_url = try arena.dupe(u8, q.columnText(0)),
            .canonical_url = try arena.dupe(u8, q.columnText(1)),
            .title = try arena.dupe(u8, q.columnText(2)),
            .final_url = try arena.dupe(u8, q.columnText(3)),
            .expected_revision = revision,
            .blocks = blocks.items,
            .original_blocks = blocks.items,
        },
        .collection = try arena.dupe(u8, q.columnText(5)),
        .legacy = q.columnInt(6) == 0,
        .content_hash = try arena.dupe(u8, q.columnText(7)),
        .meta = try arena.dupe(u8, q.columnText(8)),
    };
}

/// The hex SHA-256 of a document's evidence: kinds, headings and texts in
/// order. Offsets are left out (they follow from the texts). Generated
/// text (model descriptions) is left out too, so a reworded description
/// isn't a new revision. Public for src/research_video.zig, which names a
/// revision's frame folder by it.
pub fn contentHash(blocks: []const Block) [64]u8 {
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    for (blocks) |block| {
        sha.update(&.{@intFromEnum(block.kind)});
        sha.update(block.heading);
        sha.update(&.{0});
        // A model-generated block (an image's or a frame's description)
        // counts by what it describes, never by its wording: the picture's
        // address, its alt text and its moment. Everything else (page text,
        // transcripts, subtitles) counts by its text, speaker and times.
        if ((block.kind == .image or block.kind == .frame) and block.media.len != 0) {
            sha.update(block.media);
            sha.update(&.{0});
            sha.update(block.alt);
        } else {
            sha.update(block.text);
            sha.update(&.{0});
            sha.update(block.speaker);
        }
        sha.update(&.{0});
        var times: [16]u8 = undefined;
        std.mem.writeInt(i64, times[0..8], block.start_ms orelse -1, .little);
        std.mem.writeInt(i64, times[8..16], block.end_ms orelse -1, .little);
        sha.update(&times);
    }
    return std.fmt.bytesToHex(sha.finalResult(), .lower);
}
