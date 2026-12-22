//! Desktop Research: the embedding service's state and the background
//! indexing that makes the missing vectors.
const std = @import("std");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const embed = @import("research_embed.zig");
const llm_models = @import("llm_models.zig");
const app = @import("research_app.zig");

pub const EmbeddingStatus = struct {
    service: enum { ready, not_downloaded, service_not_running, unavailable },
    embedded: i64,
    pending: i64,
    reason: ?[]const u8 = null,
};

pub const IndexResult = struct {
    ready: bool = false,
    reason: ?[]const u8 = null,
};

const IndexJob = struct {
    collection_id: ?i64,
    id: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    next: ?*IndexJob,
};

const gpa = std.heap.smp_allocator;
var jobs_mutex: std.Io.Mutex = .init;
var jobs: ?*IndexJob = null;
var index_mutex: std.Io.Mutex = .init;

var probe_mutex: std.Io.Mutex = .init;

var index_jobs: std.atomic.Value(usize) = .init(0);

var probe_arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);

var probe: ?struct { at: i64, result: EmbeddingStatus, vector: ?store.QueryVector } = null;

pub fn embeddingService(timeout_ms: u32) embed.ServiceEmbedder {
    return .{ .io = app.io(), .env = app.env(), .gpa = std.heap.smp_allocator, .timeout_ms = timeout_ms };
}

pub fn serviceStatus(arena: std.mem.Allocator) !EmbeddingStatus {
    if (embed.discover(app.io(), arena, app.env()) != null)
        return .{ .service = .ready, .embedded = 0, .pending = 0 };
    const dirs = try app.llmDirs(arena);
    const downloaded = llm_models.embeddingModel(app.io(), arena, dirs) != null;
    return .{
        .service = if (downloaded) .service_not_running else .not_downloaded,
        .embedded = 0,
        .pending = 0,
        .reason = if (downloaded) "Embedding service not running" else "EmbeddingGemma model not downloaded",
    };
}

pub fn checkEmbeddings(arena: std.mem.Allocator, service: embed.Embedder, query: []const u8, vector: *?store.QueryVector) !EmbeddingStatus {
    var diag: embed.Diag = .{};
    vector.* = try embed.embedQuery(service, arena, query, &diag);
    return .{
        .service = if (vector.* != null) .ready else .unavailable,
        .embedded = 0,
        .pending = 0,
        .reason = if (vector.* != null) null else if (diag.message.len > 0) diag.message else "Embeddings unavailable",
    };
}

pub fn withCoverage(arena: std.mem.Allocator, initial: EmbeddingStatus, coverage: store.Coverage, vector: ?store.QueryVector) !EmbeddingStatus {
    var status = initial;
    status.embedded = coverage.embedded;
    status.pending = coverage.pending;
    if (status.reason != null) return status;
    if (coverage.generation) |generation| if (vector) |qv| {
        if (!std.mem.eql(u8, generation.manifest.model_digest, qv.model_digest) or generation.manifest.dims != qv.vector.len)
            status.reason = "Embedding model changed";
    };
    if (status.reason == null and coverage.embedded == 0)
        status.reason = if (coverage.pending > 0)
            try pendingReason(arena, coverage.pending)
        else
            "No vectors in this collection";
    return status;
}

fn pendingReason(arena: std.mem.Allocator, pending: i64) ![]const u8 {
    return std.fmt.allocPrint(arena, "Vectors pending: {d}", .{pending});
}

fn indexPending(arena: std.mem.Allocator, job: *IndexJob) !IndexResult {
    while (!index_mutex.tryLock()) {
        if (job.cancel.load(.acquire)) return error.IndexStopped;
        try app.io().sleep(.fromMilliseconds(50), .awake);
    }
    defer index_mutex.unlock(app.io());
    const db = try app.openLibrary(arena);
    defer db.close();
    const scope = try app.libraryScope(db, arena, job.collection_id);
    var service = embeddingService(embed.ServiceEmbedder.index_timeout_ms);
    service.cancel = &job.cancel;
    if (job.cancel.load(.acquire)) return error.IndexStopped;
    return indexScope(db, arena, scope, try serviceStatus(arena), service.embedder());
}

pub fn indexScope(db: store.Store, arena: std.mem.Allocator, scope: store.Scope, status: EmbeddingStatus, service: embed.Embedder) !IndexResult {
    switch (status.service) {
        .not_downloaded => return .{ .reason = "Install embeddinggemma-300M-Q8_0.gguf in a GhostPen model folder, then restart GhostPen and index again." },
        .service_not_running => return .{ .reason = "Start or restart the GhostPen model service, then index again." },
        .unavailable => return .{ .reason = status.reason orelse "Embeddings unavailable" },
        .ready => {},
    }
    var diag: embed.Diag = .{};
    const result = embed.index(db, std.heap.smp_allocator, arena, service, scope, &diag) catch |err|
        return .{ .reason = if (diag.message.len > 0) diag.message else @errorName(err) };
    if (!result.active) return .{ .reason = "Embedding model changed. Index all collections to finish switching models." };
    const coverage = try db.coverage(arena, scope);
    if (coverage.pending > 0)
        return .{ .reason = try pendingReason(arena, coverage.pending) };
    return .{ .ready = true };
}

fn indexWorker(job: *IndexJob) void {
    defer gpa.destroy(job);
    defer gpa.free(job.id);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    // A probe that started before this job must finish before indexing starts.
    const result = runIndexJob(scratch.allocator(), job) catch |err| IndexResult{ .reason = @errorName(err) };
    jobs_mutex.lockUncancelable(app.io());
    var link = &jobs;
    while (link.* != job) link = &link.*.?.next;
    link.* = job.next;
    const cancelled = job.cancel.load(.acquire);
    _ = index_jobs.fetchSub(1, .release);
    jobs_mutex.unlock(app.io());
    if (job.id.len > 0) app.events.emit(.@"ghostpen://research-progress", .{
        .job_id = job.id,
        .stage = if (result.ready and !cancelled) .ready else .keyword_only,
        .reason = if (cancelled) "Indexing stopped." else result.reason,
    });
}

fn runIndexJob(arena: std.mem.Allocator, job: *IndexJob) !IndexResult {
    while (!probe_mutex.tryLock()) {
        if (job.cancel.load(.acquire)) return error.IndexStopped;
        try app.io().sleep(.fromMilliseconds(50), .awake);
    }
    probe_mutex.unlock(app.io());
    return indexPending(arena, job);
}

pub fn startIndex(collection_id: ?i64, job_id: []const u8) !void {
    const job = try gpa.create(IndexJob);
    errdefer gpa.destroy(job);
    const id = try gpa.dupe(u8, job_id);
    errdefer gpa.free(id);
    jobs_mutex.lockUncancelable(app.io());
    defer jobs_mutex.unlock(app.io());
    job.* = .{ .collection_id = collection_id, .id = id, .next = jobs };
    jobs = job;
    _ = index_jobs.fetchAdd(1, .acq_rel);
    errdefer {
        jobs = job.next;
        _ = index_jobs.fetchSub(1, .release);
    }
    if (job_id.len > 0) app.progress(job_id, .embedding);
    const thread = try std.Thread.spawn(.{}, indexWorker, .{job});
    thread.detach();
}

pub const Commands = struct {
    pub fn research_stop_index(_: std.mem.Allocator, args: struct { job_id: []const u8 }) bool {
        if (args.job_id.len == 0) return false;
        jobs_mutex.lockUncancelable(app.io());
        defer jobs_mutex.unlock(app.io());
        var current = jobs;
        while (current) |job| : (current = job.next) {
            if (!std.mem.eql(u8, job.id, args.job_id)) continue;
            job.cancel.store(true, .release);
            return true;
        }
        return false;
    }

    pub fn research_embedding_status(arena: std.mem.Allocator, args: struct { collection_id: ?i64 = null }) !EmbeddingStatus {
        const db = try app.openLibrary(arena);
        defer db.close();
        const coverage = try db.coverage(arena, try app.libraryScope(db, arena, args.collection_id));
        probe_mutex.lockUncancelable(app.io());
        defer probe_mutex.unlock(app.io());
        if (index_jobs.load(.acquire) > 0)
            return withCoverage(arena, .{ .service = .ready, .embedded = 0, .pending = 0, .reason = "Indexing embeddings…" }, coverage, null);
        const availability = try serviceStatus(arena);
        if (availability.service != .ready) {
            probe = null;
            return withCoverage(arena, availability, coverage, null);
        }
        const now = std.Io.Clock.awake.now(app.io()).toMilliseconds();
        if (probe == null or now - probe.?.at >= 60_000) {
            probe = null;
            _ = probe_arena.reset(.free_all);
            var service = embeddingService(embed.ServiceEmbedder.query_timeout_ms);
            var vector: ?store.QueryVector = null;
            const result = try checkEmbeddings(probe_arena.allocator(), service.embedder(), "probe", &vector);
            probe = .{ .at = now, .result = result, .vector = vector };
        }
        var result = try withCoverage(arena, probe.?.result, coverage, probe.?.vector);
        if (result.reason) |reason| result.reason = try arena.dupe(u8, reason);
        return result;
    }

    pub fn research_embed_pending(_: std.mem.Allocator, args: struct { collection_id: ?i64 = null, job_id: []const u8 }) !void {
        startIndex(args.collection_id, args.job_id) catch
            return oriel.ipc.fail("Could not start indexing. Try Index now.", .{});
    }
};
