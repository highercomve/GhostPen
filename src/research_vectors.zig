//! Research's evidence store: vectors and the generations they belong to
//! (one embedding model file, prefix and chunker version each).

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("research_types.zig");
const Error = types.Error;
const Scope = types.Scope;
const Manifest = types.Manifest;
const GenerationStatus = types.GenerationStatus;
const Generation = types.Generation;
const Pending = types.Pending;
const VectorRow = types.VectorRow;
const Attached = types.Attached;
const Coverage = types.Coverage;
const scopeJson = types.scopeJson;

/// Bind what tells one manifest from another (digest, prefix and chunker
/// versions, size, normalisation) to the five parameters from `first` on.
fn bindManifest(q: sqlite.Stmt, first: u15, manifest: Manifest) Error!void {
    try q.bindText(first, manifest.model_digest);
    try q.bindInt(first + 1, manifest.prefix_version);
    try q.bindInt(first + 2, manifest.chunker_version);
    try q.bindInt(first + 3, manifest.dims);
    try q.bindText(first + 4, manifest.normalisation);
}

/// The generation of `manifest`, made when new: active when there is
/// none (the first vectors are searchable as they arrive), else
/// building beside the active one. A retired one starts building again.
pub fn ensureGeneration(db: sqlite.Db, arena: std.mem.Allocator, manifest: Manifest) Error!Generation {
    try db.begin(.immediate);
    errdefer db.rollback();
    const has_active = (try db.queryInt("SELECT 1 FROM generations WHERE status = 'active'")) != null;
    const status: []const u8 = if (has_active) "building" else "active";
    {
        const ins = try db.prepare(
            \\INSERT OR IGNORE INTO generations(model, model_digest, prefix_version, chunker_version, dims, normalisation, status, created_at)
            \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, unixepoch())
        );
        defer ins.finalize();
        try ins.bindText(1, manifest.model);
        try bindManifest(ins, 2, manifest);
        try ins.bindText(7, status);
        try ins.run();
    }
    {
        const revive = try db.prepare(
            \\UPDATE generations SET status = ?6
            \\WHERE status = 'retired' AND model_digest = ?1 AND prefix_version = ?2
            \\  AND chunker_version = ?3 AND dims = ?4 AND normalisation = ?5
        );
        defer revive.finalize();
        try bindManifest(revive, 1, manifest);
        try revive.bindText(6, status);
        try revive.run();
    }
    const found = try generationWhere(db, arena,
        \\model_digest = ?1 AND prefix_version = ?2 AND chunker_version = ?3 AND dims = ?4 AND normalisation = ?5
    , manifest);
    try db.commit();
    return found orelse error.Sqlite;
}

/// Write the vectors of some blocks into `generation_id`, all or none.
/// Under the write lock it looks again: a block whose revision is no
/// longer its source's current one is dropped, and nothing is written
/// into a retired generation. Writing the same rows twice leaves the
/// same rows.
pub fn attachVectors(db: sqlite.Db, generation_id: i64, rows: []const VectorRow) Error!Attached {
    var result: Attached = .{};
    if (rows.len == 0) return result;
    try db.begin(.immediate);
    errdefer db.rollback();

    const dims: i64 = blk: {
        const gen = try db.prepare("SELECT dims FROM generations WHERE id = ?1 AND status IN ('active','building')");
        defer gen.finalize();
        try gen.bindInt(1, generation_id);
        if (try gen.step()) break :blk gen.columnInt(0);
        db.rollback();
        result.generation_retired = true;
        result.discarded = countBlocks(rows);
        return result;
    };

    const current = try db.prepare(
        \\SELECT 1 FROM evidence e JOIN sources s ON s.current_revision_id = e.revision_id
        \\WHERE e.id = ?1 AND e.revision_id = ?2
    );
    defer current.finalize();
    const clear = try db.prepare("DELETE FROM evidence_vectors WHERE evidence_id = ?1 AND generation = ?2");
    defer clear.finalize();
    const ins = try db.prepare(
        \\INSERT INTO evidence_vectors(evidence_id, generation, chunk, char_start, char_end, tokens, vector)
        \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
    );
    defer ins.finalize();

    var block: i64 = 0;
    var keep = false;
    for (rows) |row| {
        if (row.vector.len != @as(usize, @intCast(dims))) return error.ResearchBadVector;
        if (row.evidence_id != block) {
            block = row.evidence_id;
            try current.bindInt(1, row.evidence_id);
            try current.bindInt(2, row.revision_id);
            keep = try current.step();
            current.reset();
            if (keep) {
                result.attached += 1;
                try clear.bindInt(1, row.evidence_id);
                try clear.bindInt(2, generation_id);
                try clear.run();
            } else result.discarded += 1;
        }
        if (!keep) continue;
        try ins.bindInt(1, row.evidence_id);
        try ins.bindInt(2, generation_id);
        try ins.bindInt(3, row.chunk);
        try ins.bindInt(4, @intCast(row.char_start));
        try ins.bindInt(5, @intCast(row.char_end));
        try ins.bindInt(6, @intCast(row.tokens));
        try ins.bindBlob(7, std.mem.sliceAsBytes(row.vector));
        try ins.run();
    }
    try db.commit();
    return result;
}

/// Make a building generation the active one when every block of every
/// current revision has a vector in it (checked under the write lock,
/// so a publish can't slip in between); the one it replaces is retired
/// and its vectors deleted. True when `generation_id` is active now.
pub fn promoteGeneration(db: sqlite.Db, generation_id: i64) Error!bool {
    try db.begin(.immediate);
    errdefer db.rollback();
    const status = blk: {
        const q = try db.prepare("SELECT status FROM generations WHERE id = ?1");
        defer q.finalize();
        try q.bindInt(1, generation_id);
        if (!try q.step()) break :blk GenerationStatus.retired;
        break :blk std.meta.stringToEnum(GenerationStatus, q.columnText(0)) orelse .retired;
    };
    if (status != .building) {
        db.rollback();
        return status == .active;
    }
    const missing = blk: {
        const q = try db.prepare(
            \\SELECT count(*) FROM evidence e JOIN sources s ON s.current_revision_id = e.revision_id
            \\WHERE length(e.text) > 0
            \\  AND NOT EXISTS (SELECT 1 FROM evidence_vectors v WHERE v.evidence_id = e.id AND v.generation = ?1)
        );
        defer q.finalize();
        try q.bindInt(1, generation_id);
        break :blk if (try q.step()) q.columnInt(0) else 0;
    };
    if (missing > 0) {
        db.rollback();
        return false;
    }
    const swap = try db.prepare(
        \\UPDATE generations SET status = 'retired' WHERE status = 'active'
    );
    defer swap.finalize();
    try swap.run();
    const up = try db.prepare("UPDATE generations SET status = 'active' WHERE id = ?1");
    defer up.finalize();
    try up.bindInt(1, generation_id);
    try up.run();
    try db.exec("DELETE FROM evidence_vectors WHERE generation IN (SELECT id FROM generations WHERE status = 'retired')");
    try db.commit();
    return true;
}

/// The generation search reads, or null before the first vectors.
pub fn activeGeneration(db: sqlite.Db, arena: std.mem.Allocator) Error!?Generation {
    return generationWhere(db, arena, "status = 'active'", null);
}

fn generationWhere(db: sqlite.Db, arena: std.mem.Allocator, comptime where: []const u8, manifest: ?Manifest) Error!?Generation {
    const q = try db.prepare(
        "SELECT id, status, model, model_digest, prefix_version, chunker_version, dims, normalisation FROM generations WHERE " ++ where,
    );
    defer q.finalize();
    if (manifest) |m| try bindManifest(q, 1, m);
    if (!try q.step()) return null;
    return .{
        .id = q.columnInt(0),
        .status = std.meta.stringToEnum(GenerationStatus, q.columnText(1)) orelse .retired,
        .manifest = .{
            .model = try arena.dupe(u8, q.columnText(2)),
            .model_digest = try arena.dupe(u8, q.columnText(3)),
            .prefix_version = @intCast(q.columnInt(4)),
            .chunker_version = @intCast(q.columnInt(5)),
            .dims = @intCast(q.columnInt(6)),
            .normalisation = try arena.dupe(u8, q.columnText(7)),
        },
    };
}

/// Up to `limit` blocks of the scope's current revisions that have no
/// vector in `generation_id`, in ID order from `after_id` on (so a
/// block that can't be embedded is passed, not asked for forever).
pub fn pendingEvidence(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope, generation_id: i64, after_id: i64, limit: usize) Error![]Pending {
    if (scope.ids.len == 0) return &.{};
    const q = try db.prepare(
        \\SELECT e.id, e.revision_id, e.text
        \\FROM evidence e JOIN sources s ON s.current_revision_id = e.revision_id
        \\WHERE e.id > ?1 AND length(e.text) > 0
        \\  AND EXISTS (SELECT 1 FROM memberships m
        \\              WHERE m.source_id = s.id
        \\                AND m.collection_id IN (SELECT value FROM json_each(?2)))
        \\  AND NOT EXISTS (SELECT 1 FROM evidence_vectors v WHERE v.evidence_id = e.id AND v.generation = ?3)
        \\ORDER BY e.id LIMIT ?4
    );
    defer q.finalize();
    try q.bindInt(1, after_id);
    try q.bindText(2, try scopeJson(arena, scope));
    try q.bindInt(3, generation_id);
    try q.bindInt(4, @intCast(@max(limit, 1)));
    var out: std.ArrayList(Pending) = .empty;
    while (try q.step()) try out.append(arena, .{
        .evidence_id = q.columnInt(0),
        .revision_id = q.columnInt(1),
        .text = try arena.dupe(u8, q.columnText(2)),
    });
    return out.items;
}

/// How many blocks of the scope's current revisions have vectors in the
/// active generation, and how many wait.
pub fn coverage(db: sqlite.Db, arena: std.mem.Allocator, scope: Scope) Error!Coverage {
    const active = try activeGeneration(db, arena);
    if (scope.ids.len == 0) return .{ .generation = active, .embedded = 0, .pending = 0 };
    const q = try db.prepare(
        \\SELECT count(*),
        \\       coalesce(sum(EXISTS (SELECT 1 FROM evidence_vectors v WHERE v.evidence_id = e.id AND v.generation = ?2)), 0)
        \\FROM evidence e JOIN sources s ON s.current_revision_id = e.revision_id
        \\WHERE length(e.text) > 0
        \\  AND EXISTS (SELECT 1 FROM memberships m
        \\              WHERE m.source_id = s.id
        \\                AND m.collection_id IN (SELECT value FROM json_each(?1)))
    );
    defer q.finalize();
    try q.bindText(1, try scopeJson(arena, scope));
    try q.bindInt(2, if (active) |g| g.id else 0);
    _ = try q.step();
    const embedded = q.columnInt(1);
    return .{ .generation = active, .embedded = embedded, .pending = q.columnInt(0) - embedded };
}

/// Blocks in `rows` (their chunks are adjacent).
fn countBlocks(rows: []const VectorRow) usize {
    var n: usize = 0;
    var last: i64 = 0;
    for (rows) |row| {
        if (row.evidence_id != last) n += 1;
        last = row.evidence_id;
    }
    return n;
}
