//! Research's embeddings: the vectors that let a search find a passage by
//! what it means, not only by its words.
//!
//! The vectors come from the GhostPen model service that is already running
//! (`POST /v1/embeddings`, found through the `models.json` discovery file):
//! this process never loads a model itself, so there is one embedding
//! runner on the GPU however many `ghostpen research` commands run. With no
//! service, nothing here works and keyword search carries on alone.
//!
//! The indexer (`index`) reads the blocks that have no vector yet, cuts
//! each into chunks, puts GhostReel's document prefix in front of each
//! (the service embeds exactly the text it is sent) and asks for the
//! vectors in batches. The service is told to refuse a text longer than the
//! model reads instead of embedding its start: a refused chunk is cut in
//! two and asked again, so no vector ever stands for half of its text. Each
//! vector is checked (768 numbers, finite, not all zero, length 1) before
//! it is stored. The model file's digest, with the prefix and chunker
//! versions here, names the generation the vectors belong to
//! (src/research_store.zig).

const std = @import("std");
const builtin = @import("builtin");
const store = @import("research_store.zig");
const embedding_http = @import("research_embed_http.zig");
const discovery = @import("model_discovery.zig");
const text_cut = @import("text.zig");

/// The prefixes below. A change makes new vectors incomparable with the old
/// ones, so it starts a new generation.
pub const prefix_version: u32 = 1;
/// `split` and `halve` below, and `first_chunk_bytes`: the same.
pub const chunker_version: u32 = 1;
pub const dims = store.vector_dims;

/// embeddinggemma's retrieval prompt for a document, as GhostReel writes it
/// (ghostreel-core `embed::doc_text`).
const doc_prefix = "title: none | text: ";
/// The same for a query (`embed::query_text`).
const query_prefix = "task: search result | query: ";

/// A chunk's size at the first cut. A token is some three to four bytes of
/// prose, so this is about half of embeddinggemma's 2048 tokens; text that
/// is denser in tokens (code, CJK) is found out by the service's refusal
/// and cut again.
pub const first_chunk_bytes = 4000;
/// A chunk this short is never cut again: it fits any context, so a
/// refusal of it is a failure, not a length.
const min_chunk_bytes = 64;
/// Texts in one request (the service takes 256 and 4 MB).
const batch_texts = 16;
/// Blocks read from the database per round.
const round_blocks = 64;
/// Rounds of one `index` call: 64 000 blocks.
const max_rounds = 1000;
/// How far a stored vector's length may be from 1.
const norm_tolerance = 1e-3;

pub fn docText(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(arena, u8, &.{ doc_prefix, text });
}

pub fn queryText(arena: std.mem.Allocator, query: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(arena, u8, &.{ query_prefix, query });
}

// ---- chunks ---------------------------------------------------------------

/// A piece of a block's text, as byte offsets into it.
pub const Chunk = struct {
    start: usize,
    end: usize,

    fn len(self: Chunk) usize {
        return self.end - self.start;
    }
};

/// Where to cut `text` so the first piece has at most `max` bytes (`max` is
/// less than its length): after the last line break in the second half of
/// that piece, else after the last space there, else at `max` moved back to
/// a character boundary. Never 0.
fn cutAt(text: []const u8, max: usize) usize {
    return text_cut.cutPoint(text, max / 2, max, .after);
}

/// `text` cut into chunks of at most `max_bytes`, in order, covering all of
/// it. Empty text has no chunk.
pub fn split(arena: std.mem.Allocator, text: []const u8, max_bytes: usize) error{OutOfMemory}![]Chunk {
    std.debug.assert(max_bytes > 0);
    var out: std.ArrayList(Chunk) = .empty;
    var start: usize = 0;
    while (text.len - start > max_bytes) {
        const cut = start + cutAt(text[start..], max_bytes);
        try out.append(arena, .{ .start = start, .end = cut });
        start = cut;
    }
    if (start < text.len) try out.append(arena, .{ .start = start, .end = text.len });
    return out.items;
}

/// A chunk the model can't read whole, as two that each may: cut at the
/// last boundary of its second quarter, so neither is longer than three
/// quarters of it.
pub fn halve(text: []const u8, chunk: Chunk) [2]Chunk {
    std.debug.assert(chunk.len() >= 4 and chunk.end <= text.len);
    const piece = text[chunk.start..chunk.end];
    const cut = chunk.start + cutAt(piece, piece.len / 2);
    return .{ .{ .start = chunk.start, .end = cut }, .{ .start = cut, .end = chunk.end } };
}

// ---- the embedder -----------------------------------------------------------

pub const EmbedError = error{
    OutOfMemory,
    /// No model service, or it is busy or doesn't answer: try later.
    EmbedUnavailable,
    /// A text is longer than the model reads (`Diag.too_long` says which).
    EmbedTooLong,
    /// The service answered something that can't be used (`Diag.message`).
    EmbedFailed,
};

pub const Diag = struct {
    /// `EmbedTooLong`: the refused text's index in the request, when the
    /// service named it.
    too_long: ?usize = null,
    /// A sentence for the user.
    message: []const u8 = "",
};

/// What one request returns: a vector and a token count per text.
pub const Batch = struct {
    vectors: []const []const f32,
    tokens: []const usize,
    /// The tokens the model reads of one text.
    n_ctx: usize,
    model: []const u8,
    /// "sha256:<hex>" of the model file.
    digest: []const u8,
};

/// Something that embeds texts exactly as given: the model service, or a
/// fake in tests.
pub const Embedder = struct {
    ctx: ?*anyopaque,
    embedFn: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, texts: []const []const u8, diag: *Diag) EmbedError!Batch,

    /// The vectors of `texts`, checked: one per text, each `dims` finite
    /// numbers of length 1, from a model that says what it is, and none
    /// made from a text cut at the context.
    pub fn embed(self: Embedder, arena: std.mem.Allocator, texts: []const []const u8, diag: *Diag) EmbedError!Batch {
        std.debug.assert(texts.len > 0);
        diag.* = .{};
        const batch = try self.embedFn(self.ctx, arena, texts, diag);
        if (batch.vectors.len != texts.len or batch.tokens.len != texts.len)
            return failed(diag, "the model service answered with the wrong number of vectors");
        // An older service reports neither: it would cut a long text
        // without saying so, and its vectors can't be told from another
        // model's.
        if (batch.digest.len == 0 or batch.n_ctx == 0)
            return failed(diag, "the running GhostPen is too old to embed for Research (it doesn't report its embedding model): update and restart it");
        for (batch.tokens, 0..) |tokens, i| {
            if (tokens == 0) return failed(diag, "the model service didn't count a text's tokens");
            if (tokens > batch.n_ctx) {
                diag.too_long = i;
                return error.EmbedTooLong;
            }
        }
        for (batch.vectors) |vector| {
            if (!validVector(vector)) return failed(diag, "the embedding model returned a vector that isn't 768 finite numbers of length 1");
        }
        return batch;
    }
};

fn failed(diag: *Diag, message: []const u8) error{EmbedFailed} {
    diag.message = message;
    return error.EmbedFailed;
}

/// `dims` finite numbers, not all zero, of Euclidean length 1.
pub fn validVector(vector: []const f32) bool {
    if (vector.len != dims) return false;
    var sum: f64 = 0;
    for (vector) |x| {
        if (!std.math.isFinite(x)) return false;
        sum += @as(f64, x) * @as(f64, x);
    }
    return sum > 0 and @abs(@sqrt(sum) - 1.0) <= norm_tolerance;
}

/// A query's vector with the model that made it, or null (and why in
/// `diag`) when it can't be had now.
pub fn embedQuery(embedder: Embedder, arena: std.mem.Allocator, query: []const u8, diag: *Diag) error{OutOfMemory}!?store.QueryVector {
    const text = try queryText(arena, query);
    const batch = embedder.embed(arena, &.{text}, diag) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.EmbedTooLong => {
            diag.message = "the query is longer than the embedding model reads";
            return null;
        },
        error.EmbedUnavailable, error.EmbedFailed => return null,
    };
    return .{ .vector = batch.vectors[0], .model_digest = batch.digest };
}

// ---- the indexer ------------------------------------------------------------

pub const Progress = struct {
    /// The generation the vectors went into.
    generation: ?store.Generation = null,
    /// Blocks whose vectors were written, and the chunks they made.
    blocks: usize = 0,
    chunks: usize = 0,
    /// Chunks the service refused as too long and that were cut in two.
    resplit: usize = 0,
    /// Blocks dropped at the write: their source was captured again while
    /// they were being embedded.
    discarded: usize = 0,
    /// Blocks the service failed on even alone: skipped this round (they
    /// stay pending, and the generation can't take over until they embed).
    failed: usize = 0,
    /// The generation is what search reads (false: it is still being built
    /// beside the active one, and other collections wait to be embedded).
    active: bool = false,
};

pub const IndexError = EmbedError || store.Error;

/// Embed every block of the scope's current revisions that has no vector
/// in the running model's generation, and attach them: each round in its
/// own transaction after the publish, so a stop in the middle keeps what
/// was done and the next run goes on from there. `gpa` backs a per-round
/// arena; `arena` keeps what `Progress` points at.
pub fn index(db: store.Store, gpa: std.mem.Allocator, arena: std.mem.Allocator, embedder: Embedder, scope: store.Scope, diag: *Diag) IndexError!Progress {
    var progress: Progress = .{};
    var round_state: std.heap.ArenaAllocator = .init(gpa);
    defer round_state.deinit();

    // Which model answers decides the generation: asked before any block.
    const generation = blk: {
        const probe = try embedder.embed(round_state.allocator(), &.{try docText(round_state.allocator(), "probe")}, diag);
        break :blk try db.ensureGeneration(arena, .{
            .model = probe.model,
            .model_digest = probe.digest,
            .prefix_version = prefix_version,
            .chunker_version = chunker_version,
        });
    };
    progress.generation = generation;

    var after: i64 = 0;
    var rounds: usize = 0;
    while (rounds < max_rounds) : (rounds += 1) {
        _ = round_state.reset(.retain_capacity);
        const round = round_state.allocator();
        const pending = try db.pendingEvidence(round, scope, generation.id, after, round_blocks);
        if (pending.len == 0) break;
        after = pending[pending.len - 1].evidence_id;

        const rows = try embedBlocks(round, embedder, pending, generation.manifest.model_digest, &progress, diag);
        const attached = try db.attachVectors(generation.id, rows);
        progress.blocks += attached.attached;
        progress.discarded += attached.discarded;
        if (attached.generation_retired) {
            diag.message = "the embedding model was replaced while this ran: run `ghostpen research embed` again";
            return error.EmbedFailed;
        }
    }
    progress.active = try db.promoteGeneration(generation.id);
    return progress;
}

/// One chunk waiting for its vector.
const Item = struct { block: usize, chunk: Chunk };

/// One round of embedding: the chunks still to send, the rows made so far
/// and how the service is being asked.
const Round = struct {
    arena: std.mem.Allocator,
    pending: []const store.Pending,
    queue: std.ArrayList(Item) = .empty,
    rows: std.ArrayList(store.VectorRow) = .empty,
    /// The first chunk of `queue` not embedded yet.
    next: usize = 0,
    batch_size: usize = batch_texts,
    refusals: usize = 0,
    /// Every refusal cuts a chunk longer than `min_chunk_bytes` in two (or,
    /// once, turns batches into single texts): no more of them than this.
    max_refusals: usize = 0,
    chunk_of_block: u32 = 0,

    /// Every block cut into its first chunks, in order.
    fn init(arena: std.mem.Allocator, pending: []const store.Pending) error{OutOfMemory}!Round {
        var round: Round = .{ .arena = arena, .pending = pending };
        var total_bytes: usize = 0;
        for (pending, 0..) |block, i| {
            total_bytes += block.text.len;
            for (try split(arena, block.text, first_chunk_bytes)) |chunk| try round.queue.append(arena, .{ .block = i, .chunk = chunk });
        }
        round.max_refusals = total_bytes / (min_chunk_bytes / 2) + pending.len + 1;
        return round;
    }

    /// The service refused a text of `items` as too long: cut it in two and
    /// ask again (or, when it didn't say which, ask one text at a time).
    fn tooLong(round: *Round, items: []const Item, progress: *Progress, diag: *Diag) EmbedError!void {
        round.refusals += 1;
        if (round.refusals > round.max_refusals) return failed(diag, "the model service keeps refusing a text as too long");
        const bad = diag.too_long orelse if (items.len == 1) @as(usize, 0) else {
            // It didn't say which: one text per request tells.
            round.batch_size = 1;
            return;
        };
        if (bad >= items.len) return failed(diag, "the model service refused a text that wasn't sent");
        const item = items[bad];
        if (item.chunk.len() <= min_chunk_bytes) return failed(diag, "the model service refuses even a short text as too long");
        const halves = halve(round.pending[item.block].text, item.chunk);
        round.queue.items[round.next + bad].chunk = halves[0];
        try round.queue.insert(round.arena, round.next + bad + 1, .{ .block = item.block, .chunk = halves[1] });
        progress.resplit += 1;
    }

    /// The service failed on `items`. One bad text fails its whole batch:
    /// alone, each one tells which; a block that fails alone is skipped,
    /// not retried forever.
    fn refused(round: *Round, items: []const Item, progress: *Progress) void {
        if (items.len > 1) {
            round.batch_size = 1;
            return;
        }
        const bad_block = items[0].block;
        var end = round.next;
        while (end < round.queue.items.len and round.queue.items[end].block == bad_block) end += 1;
        // A block is stored whole or not at all: its chunks already
        // embedded this round go too.
        const rows = &round.rows;
        while (rows.items.len > 0 and rows.items[rows.items.len - 1].evidence_id == round.pending[bad_block].evidence_id) _ = rows.pop();
        progress.failed += 1;
        round.next = end;
    }

    /// The vectors of `items` as rows, each block's chunks numbered from 0.
    fn attach(round: *Round, items: []const Item, batch: Batch) EmbedError!void {
        for (items, batch.vectors, batch.tokens, round.next..) |item, vector, tokens, at| {
            if (at == 0 or round.queue.items[at - 1].block != item.block) round.chunk_of_block = 0;
            const block = round.pending[item.block];
            try round.rows.append(round.arena, .{
                .evidence_id = block.evidence_id,
                .revision_id = block.revision_id,
                .chunk = round.chunk_of_block,
                .char_start = item.chunk.start,
                .char_end = item.chunk.end,
                .tokens = tokens,
                .vector = try normalised(round.arena, vector),
            });
            round.chunk_of_block += 1;
        }
        round.next += items.len;
    }
};

/// The vectors of `pending`'s blocks as rows to attach, a block's chunks
/// together and in order. A chunk the service refuses as too long is cut
/// in two and asked again.
fn embedBlocks(arena: std.mem.Allocator, embedder: Embedder, pending: []const store.Pending, digest: []const u8, progress: *Progress, diag: *Diag) EmbedError![]store.VectorRow {
    var round: Round = try .init(arena, pending);
    while (round.next < round.queue.items.len) {
        const items = round.queue.items[round.next..@min(round.next + round.batch_size, round.queue.items.len)];
        const texts = try arena.alloc([]const u8, items.len);
        for (items, texts) |item, *text| text.* = try docText(arena, pending[item.block].text[item.chunk.start..item.chunk.end]);

        const batch = embedder.embed(arena, texts, diag) catch |err| switch (err) {
            error.EmbedTooLong => {
                try round.tooLong(items, progress, diag);
                continue;
            },
            error.EmbedFailed => {
                round.refused(items, progress);
                continue;
            },
            else => |e| return e,
        };
        // Back to full batches once a text went through.
        round.batch_size = batch_texts;
        if (!std.mem.eql(u8, batch.digest, digest)) return failed(diag, "the embedding model changed while this ran: run `ghostpen research embed` again");
        progress.chunks += items.len;
        try round.attach(items, batch);
    }
    return round.rows.items;
}

/// A checked vector scaled to length 1 exactly (it was within the
/// tolerance): the cosine of two stored vectors is their dot product.
fn normalised(arena: std.mem.Allocator, vector: []const f32) error{OutOfMemory}![]const f32 {
    std.debug.assert(validVector(vector));
    var sum: f64 = 0;
    for (vector) |x| sum += @as(f64, x) * @as(f64, x);
    const scale: f32 = @floatCast(1.0 / @sqrt(sum));
    const out = try arena.alloc(f32, vector.len);
    for (out, vector) |*o, x| o.* = x * scale;
    return out;
}

// ---- the model service ------------------------------------------------------

/// A running GhostPen model service that has an embedding model.
pub const Service = struct {
    url: []const u8,
    /// The embedding model's name.
    model: []const u8,
    /// The process that wrote the file.
    pid: ?u32 = null,
};

/// The service a discovery file's bytes describe, or null: not GhostPen's,
/// no address, or no embedding model.
pub fn parseDiscovery(arena: std.mem.Allocator, bytes: []const u8) ?Service {
    return serviceOf(discovery.parse(arena, bytes) orelse return null);
}

fn serviceOf(d: discovery.File) ?Service {
    if (!d.capabilities.embeddings) return null;
    // Every chunk and query goes to this address: only this machine's own
    // service is trusted, never a file that points elsewhere.
    if (!isLoopbackHttp(d.url)) return null;
    return .{ .url = d.url, .model = d.models.embeddings, .pid = d.pid };
}

pub const isLoopbackHttp = discovery.isLoopbackHttp;

/// The running GhostPen's model service, from the discovery file; null
/// when there is none, it has no embedding model, or the file is left over
/// from a GhostPen that is gone.
pub fn discover(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map) ?Service {
    const service = serviceOf(discovery.read(io, arena, env) orelse return null) orelse return null;
    // Elsewhere a stale file costs one refused connection.
    if (builtin.os.tag == .linux) if (service.pid) |pid| {
        var buf: [32]u8 = undefined;
        const proc = std.fmt.bufPrint(&buf, "/proc/{d}", .{pid}) catch return null;
        std.Io.Dir.cwd().access(io, proc, .{}) catch return null;
    };
    return service;
}

/// The model service as an `Embedder`. The service is looked up at every
/// request: it may start or stop while a long-lived caller (the MCP
/// server) runs.
pub const ServiceEmbedder = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    /// How long one request may take: a model that has to load first
    /// needs seconds.
    timeout_ms: u32,
    cancel: ?*const std.atomic.Value(bool) = null,

    /// Indexing waits for a loading model and a full batch.
    pub const index_timeout_ms = 180_000;
    /// A search doesn't: past this it is a keyword search.
    pub const query_timeout_ms = 5_000;

    pub fn embedder(self: *ServiceEmbedder) Embedder {
        return .{ .ctx = self, .embedFn = embedFn };
    }

    fn embedFn(ctx: ?*anyopaque, arena: std.mem.Allocator, texts: []const []const u8, diag: *Diag) EmbedError!Batch {
        const self: *ServiceEmbedder = @ptrCast(@alignCast(ctx.?));
        if (self.cancel) |flag| if (flag.load(.acquire)) {
            diag.message = "Indexing stopped.";
            return error.EmbedUnavailable;
        };
        const service = discover(self.io, arena, self.env) orelse {
            diag.message = "the GhostPen model service isn't running (or has no embedding model)";
            return error.EmbedUnavailable;
        };
        const url = try std.fmt.allocPrint(arena, "{s}/v1/embeddings", .{service.url});
        const payload = try std.json.Stringify.valueAlloc(arena, .{ .input = texts, .model = service.model, .reject_overflow = true }, .{});
        const answer = embedding_http.post(self.io, self.gpa, arena, .{ .url = url, .payload = payload, .timeout_ms = self.timeout_ms, .cancel = self.cancel }) catch |err| {
            diag.message = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.IndexStopped => "Indexing stopped.",
                error.EmbeddingTimeout => "The embedding request timed out",
                error.ConnectionRefused => "Embedding service connection refused",
                error.StreamTooLong => "Embedding service answer too large",
                else => try std.fmt.allocPrint(arena, "Embedding service HTTP error ({s})", .{@errorName(err)}),
            };
            return error.EmbedUnavailable;
        };
        return parseReply(arena, answer.status, answer.body, diag) catch |err| {
            if (err == error.EmbedFailed and answer.status.class() != .success)
                diag.message = try std.fmt.allocPrint(arena, "Embedding service HTTP error {d}: {s}", .{ @intFromEnum(answer.status), diag.message });
            return err;
        };
    }
};

/// The service's JSON (model_server.embeddingsBody / overflowReply) as a
/// `Batch`, or the error it stands for.
pub fn parseReply(arena: std.mem.Allocator, status: std.http.Status, body: []const u8, diag: *Diag) EmbedError!Batch {
    const Reply = struct {
        data: []const struct { index: ?usize = null, embedding: []const f32 = &.{}, tokens: usize = 0, truncated: bool = false } = &.{},
        model: []const u8 = "",
        n_ctx: usize = 0,
        digest: []const u8 = "",
        @"error": ?struct { message: []const u8 = "", code: []const u8 = "", index: ?usize = null } = null,
    };
    const reply = std.json.parseFromSliceLeaky(Reply, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            if (status == .too_many_requests or status == .service_unavailable) {
                diag.message = "the model service is busy";
                return error.EmbedUnavailable;
            }
            return failed(diag, "the model service answered something that isn't an embeddings list");
        },
    };
    if (status.class() != .success) {
        const e = reply.@"error" orelse return failed(diag, "the model service refused the request");
        if (std.mem.eql(u8, e.code, "context_length_exceeded")) {
            diag.too_long = e.index;
            return error.EmbedTooLong;
        }
        diag.message = e.message;
        // Too many requests waiting, or the model can't be loaded now.
        return if (status == .too_many_requests or status == .service_unavailable) error.EmbedUnavailable else error.EmbedFailed;
    }
    const vectors = try arena.alloc([]const f32, reply.data.len);
    const tokens = try arena.alloc(usize, reply.data.len);
    @memset(vectors, &.{});
    for (reply.data, 0..) |item, i| {
        const at = item.index orelse i;
        if (at >= vectors.len) return failed(diag, "the model service numbered its vectors wrongly");
        // Embedded from its start only: as good as refused.
        if (item.truncated) {
            diag.too_long = at;
            return error.EmbedTooLong;
        }
        vectors[at] = item.embedding;
        tokens[at] = item.tokens;
    }
    return .{ .vectors = vectors, .tokens = tokens, .n_ctx = reply.n_ctx, .model = reply.model, .digest = reply.digest };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "GhostReel's prefixes, to the byte" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("title: none | text: The ghost orchid has no leaves.", try docText(arena, "The ghost orchid has no leaves."));
    try testing.expectEqualStrings("task: search result | query: which moth pollinates it?", try queryText(arena, "which moth pollinates it?"));
    try testing.expectEqualStrings("title: none | text: ", try docText(arena, ""));
}

test "split covers the text in order, cutting at lines, then spaces, then characters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(usize, 0), (try split(arena, "", 10)).len);
    try testing.expectEqualSlices(Chunk, &.{.{ .start = 0, .end = 5 }}, try split(arena, "short", 10));

    const lines = "first line here\nsecond line here\nthird";
    const by_line = try split(arena, lines, 20);
    try testing.expectEqualStrings("first line here\n", lines[by_line[0].start..by_line[0].end]);
    try testing.expectEqualStrings("second line here\n", lines[by_line[1].start..by_line[1].end]);
    try testing.expectEqualStrings("third", lines[by_line[2].start..by_line[2].end]);

    const words = "alpha beta gamma delta epsilon";
    const by_word = try split(arena, words, 12);
    try testing.expectEqualStrings("alpha beta ", words[by_word[0].start..by_word[0].end]);

    // No break to cut at: never inside a character ("é" is two bytes).
    const accents = "ééééééé";
    var end: usize = 0;
    for (try split(arena, accents, 5)) |chunk| {
        try testing.expectEqual(end, chunk.start);
        try testing.expect(chunk.end - chunk.start <= 5);
        try testing.expect(std.unicode.utf8ValidateSlice(accents[chunk.start..chunk.end]));
        end = chunk.end;
    }
    try testing.expectEqual(accents.len, end);

    const halves = halve(words, .{ .start = 0, .end = words.len });
    try testing.expectEqual(halves[0].end, halves[1].start);
    try testing.expectEqualStrings("alpha beta ", words[halves[0].start..halves[0].end]);
    try testing.expectEqualStrings("gamma delta epsilon", words[halves[1].start..halves[1].end]);
}

test "a vector is 768 finite numbers of length 1, or it is refused" {
    var v: [dims]f32 = @splat(0);
    try testing.expect(!validVector(&v));
    v[3] = 1;
    try testing.expect(validVector(&v));
    try testing.expect(!validVector(v[0 .. dims - 1]));
    v[3] = 0.9;
    try testing.expect(!validVector(&v));
    v[3] = 1;
    v[9] = std.math.nan(f32);
    try testing.expect(!validVector(&v));
    v[9] = std.math.inf(f32);
    try testing.expect(!validVector(&v));
}

/// An embedder with no model: a text's "tokens" are its bytes after the
/// document prefix, the context is `n_ctx` of them, and the vector points
/// along the axis of the text's first byte.
const FakeEmbedder = struct {
    n_ctx: usize = 1000,
    digest: []const u8 = "sha256:fake",
    /// Say which text is too long (the service does), or leave it out.
    names_the_text: bool = true,
    available: bool = true,
    /// A text containing this fails its whole batch (a block the model
    /// can't take, whatever the reason).
    poison: ?[]const u8 = null,
    /// What it was asked for, for the tests to read.
    requests: usize = 0,
    refusals: usize = 0,
    longest_embedded: usize = 0,
    /// Runs after each successful request (a capture landing meanwhile).
    after_request: ?*const fn (ctx: ?*anyopaque) void = null,
    after_request_ctx: ?*anyopaque = null,

    fn embedder(self: *FakeEmbedder) Embedder {
        return .{ .ctx = self, .embedFn = embedFn };
    }

    fn embedFn(ctx: ?*anyopaque, arena: std.mem.Allocator, texts: []const []const u8, diag: *Diag) EmbedError!Batch {
        const self: *FakeEmbedder = @ptrCast(@alignCast(ctx.?));
        self.requests += 1;
        if (!self.available) return error.EmbedUnavailable;
        const vectors = try arena.alloc([]const f32, texts.len);
        const tokens = try arena.alloc(usize, texts.len);
        if (self.poison) |bad| for (texts) |text| if (std.mem.indexOf(u8, text, bad) != null) return error.EmbedFailed;
        for (texts, 0..) |text, i| {
            tokens[i] = text.len;
            if (text.len > self.n_ctx) {
                self.refusals += 1;
                diag.too_long = if (self.names_the_text) i else null;
                return error.EmbedTooLong;
            }
        }
        for (texts, vectors) |text, *vector| {
            self.longest_embedded = @max(self.longest_embedded, text.len);
            const v = try arena.alloc(f32, dims);
            @memset(v, 0);
            const body = if (std.mem.startsWith(u8, text, doc_prefix)) text[doc_prefix.len..] else text[@min(query_prefix.len, text.len)..];
            v[if (body.len > 0) body[0] else 0] = 1;
            vector.* = v;
        }
        if (self.after_request) |hook| hook(self.after_request_ctx);
        return .{ .vectors = vectors, .tokens = tokens, .n_ctx = self.n_ctx, .model = "fake", .digest = self.digest };
    }
};

fn publishText(db: store.Store, collection: []const u8, url: []const u8, texts: []const []const u8) !store.Published {
    var blocks: [8]store.Block = undefined;
    var offset: usize = 0;
    for (texts, 0..) |text, i| {
        blocks[i] = .{ .kind = .paragraph, .text = text, .start = offset, .end = offset + text.len };
        offset += text.len + 2;
    }
    return db.publish(collection, .{ .submitted_url = url, .canonical_url = url, .final_url = url, .title = "Fixture", .blocks = blocks[0..texts.len] });
}

test "a chunk the service refuses as too long is cut again, never embedded from its start" {
    var t = try store.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const db = try store.Store.open(t.path, null);
    defer db.close();

    // 3000 bytes: one chunk at the first cut, but the model reads 1000
    // "tokens" (bytes here) with the prefix in them.
    const long = try arena.alloc(u8, 3000);
    for (long, 0..) |*ch, i| ch.* = if (i % 9 == 8) ' ' else 'a' + @as(u8, @intCast(i % 7));
    _ = try publishText(db, "plants", "https://example.org/long", &.{ "Short one.", long, "Zebra last." });
    const scope = try db.everything(arena);

    inline for (.{ true, false }) |names_the_text| {
        try db.db.exec("DELETE FROM evidence_vectors");
        var fake: FakeEmbedder = .{ .names_the_text = names_the_text };
        var diag: Diag = .{};
        const progress = try index(db, testing.allocator, arena, fake.embedder(), scope, &diag);
        try testing.expectEqual(@as(usize, 3), progress.blocks);
        try testing.expect(progress.resplit >= 3);
        try testing.expectEqual(progress.resplit + 3, progress.chunks);
        try testing.expect(fake.refusals >= 3);
        try testing.expect(fake.longest_embedded <= fake.n_ctx);
        try testing.expect(progress.active);

        // The long block's chunks cover it end to end, in order, each read
        // whole by the model (prefix included).
        const q = try db.db.prepare(
            \\SELECT v.chunk, v.char_start, v.char_end, v.tokens FROM evidence_vectors v
            \\JOIN evidence e ON e.id = v.evidence_id WHERE e.ordinal = 1 ORDER BY v.chunk
        );
        defer q.finalize();
        var end: i64 = 0;
        var chunk: i64 = 0;
        while (try q.step()) : (chunk += 1) {
            try testing.expectEqual(chunk, q.columnInt(0));
            try testing.expectEqual(end, q.columnInt(1));
            end = q.columnInt(2);
            try testing.expectEqual(q.columnInt(2) - q.columnInt(1) + @as(i64, doc_prefix.len), q.columnInt(3));
            try testing.expect(q.columnInt(3) <= 1000);
        }
        try testing.expectEqual(@as(i64, 3000), end);
        try testing.expectEqual(@as(i64, @intCast(progress.resplit + 1)), chunk);
        try testing.expectEqual(@as(?i64, @intCast(progress.chunks)), try db.db.queryInt("SELECT count(*) FROM evidence_vectors"));

        // Nothing left to do: a second run asks only which model answers.
        fake.requests = 0;
        const again = try index(db, testing.allocator, arena, fake.embedder(), scope, &diag);
        try testing.expectEqual(@as(usize, 0), again.blocks);
        try testing.expectEqual(@as(usize, 1), fake.requests);
    }

    // The query goes out with the query prefix and comes back with the
    // model's digest: hybrid search takes it.
    var fake: FakeEmbedder = .{};
    var diag: Diag = .{};
    const qv = (try embedQuery(fake.embedder(), arena, "Zebra", &diag)).?;
    try testing.expectEqualStrings("sha256:fake", qv.model_digest);
    const found = try db.searchHybrid(arena, scope, "nothing-matches-this", qv, 3);
    try testing.expectEqual(store.SearchMode.hybrid, found.mode);
    try testing.expectEqualStrings("Zebra last.", found.hits[0].snippet);
}

test "a block the model fails on is skipped, and the others still embed" {
    var t = try store.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const db = try store.Store.open(t.path, null);
    defer db.close();
    _ = try publishText(db, "plants", "https://example.org/mixed", &.{ "Alpha fine.", "Broken POISON here.", "Gamma fine." });
    const scope = try db.everything(arena);

    var fake: FakeEmbedder = .{ .poison = "POISON" };
    var diag: Diag = .{};
    const progress = try index(db, testing.allocator, arena, fake.embedder(), scope, &diag);
    try testing.expectEqual(@as(usize, 2), progress.blocks);
    try testing.expectEqual(@as(usize, 1), progress.failed);
    try testing.expectEqual(@as(?i64, 2), try db.db.queryInt("SELECT count(DISTINCT evidence_id) FROM evidence_vectors"));
}

test "a short text refused as too long is an error, not a loop" {
    var t = try store.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const db = try store.Store.open(t.path, null);
    defer db.close();
    _ = try publishText(db, "plants", "https://example.org/a", &.{"A paragraph of ordinary length that no context should refuse, yet this one does."});

    // A context smaller than the prefix refuses everything.
    var fake: FakeEmbedder = .{ .n_ctx = 10 };
    var diag: Diag = .{};
    try testing.expectError(error.EmbedTooLong, index(db, testing.allocator, arena, fake.embedder(), try db.everything(arena), &diag));
    fake.n_ctx = 60;
    try testing.expectError(error.EmbedFailed, index(db, testing.allocator, arena, fake.embedder(), try db.everything(arena), &diag));
    try testing.expect(diag.message.len > 0);
    try testing.expect(fake.requests < 20);
    try testing.expectEqual(@as(?i64, 0), try db.db.queryInt("SELECT count(*) FROM evidence_vectors"));
}

/// The page is captured again right after the embedder answered its
/// second request: the first is the probe, the second the old revision's
/// blocks, whose vectors are then in hand and not yet written.
const Recapture = struct {
    db: store.Store,
    requests: usize = 0,

    fn run(ctx: ?*anyopaque) void {
        const self: *Recapture = @ptrCast(@alignCast(ctx.?));
        self.requests += 1;
        if (self.requests != 2) return;
        _ = publishText(self.db, "plants", "https://example.org/a", &.{"Captured again, with other words."}) catch unreachable;
    }
};

test "vectors made from a revision that was replaced meanwhile are discarded; an offline service leaves keyword search" {
    var t = try store.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const db = try store.Store.open(t.path, null);
    defer db.close();
    _ = try publishText(db, "plants", "https://example.org/a", &.{ "First words.", "Second words." });
    const scope = try db.everything(arena);

    var offline: FakeEmbedder = .{ .available = false };
    var diag: Diag = .{};
    try testing.expectError(error.EmbedUnavailable, index(db, testing.allocator, arena, offline.embedder(), scope, &diag));
    try testing.expectEqual(@as(?store.QueryVector, null), try embedQuery(offline.embedder(), arena, "words", &diag));
    const keyword = try db.searchHybrid(arena, scope, "second", null, 5);
    try testing.expectEqual(store.SearchMode.keyword, keyword.mode);
    try testing.expectEqual(@as(usize, 1), keyword.hits.len);

    var recapture: Recapture = .{ .db = db };
    var fake: FakeEmbedder = .{ .after_request = Recapture.run, .after_request_ctx = &recapture };
    const progress = try index(db, testing.allocator, arena, fake.embedder(), scope, &diag);
    try testing.expectEqual(@as(usize, 2), progress.discarded);
    // The round after sees the new revision's block and embeds that.
    try testing.expectEqual(@as(usize, 1), progress.blocks);
    try testing.expectEqual(@as(?i64, 1), try db.db.queryInt("SELECT count(*) FROM evidence_vectors"));
    try testing.expectEqual(@as(?i64, 1), try db.db.queryInt(
        \\SELECT count(*) FROM evidence_vectors v JOIN evidence e ON e.id = v.evidence_id
        \\JOIN sources s ON s.current_revision_id = e.revision_id
    ));
}

test "the service's answers: a list, a refusal that names the text, a cut text, a busy service" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};

    const ok = try parseReply(arena, .ok,
        \\{"object":"list","model":"embeddinggemma-300M-Q8_0","n_ctx":2048,"digest":"sha256:ab",
        \\ "data":[{"object":"embedding","index":1,"embedding":[0.0,1.0],"tokens":7,"truncated":false},
        \\         {"object":"embedding","index":0,"embedding":[1.0,0.0],"tokens":5,"truncated":false}],
        \\ "usage":{"prompt_tokens":12,"total_tokens":12}}
    , &diag);
    try testing.expectEqualSlices(f32, &.{ 1, 0 }, ok.vectors[0]);
    try testing.expectEqualSlices(usize, &.{ 5, 7 }, ok.tokens);
    try testing.expectEqual(@as(usize, 2048), ok.n_ctx);
    try testing.expectEqualStrings("sha256:ab", ok.digest);

    try testing.expectError(error.EmbedTooLong, parseReply(arena, .bad_request,
        \\{"error":{"message":"input 3 is too long","type":"invalid_request_error","code":"context_length_exceeded","index":3,"tokens":2311,"n_ctx":2048}}
    , &diag));
    try testing.expectEqual(@as(?usize, 3), diag.too_long);

    diag = .{};
    try testing.expectError(error.EmbedTooLong, parseReply(arena, .ok,
        \\{"data":[{"index":0,"embedding":[1.0],"tokens":9000,"truncated":true}],"n_ctx":2048,"digest":"sha256:ab"}
    , &diag));
    try testing.expectEqual(@as(?usize, 0), diag.too_long);

    try testing.expectError(error.EmbedUnavailable, parseReply(arena, .service_unavailable,
        \\{"error":{"message":"busy: too many embedding requests waiting, retry later","type":"invalid_request_error"}}
    , &diag));
    try testing.expectError(error.EmbedFailed, parseReply(arena, .ok, "<html>", &diag));

    // An older GhostPen: OpenAI's fields only. The checked embed refuses it
    // rather than index vectors it can't vouch for.
    const Old = struct {
        fn embedFn(_: ?*anyopaque, a: std.mem.Allocator, texts: []const []const u8, d: *Diag) EmbedError!Batch {
            _ = texts;
            return parseReply(a, .ok,
                \\{"object":"list","model":"m","data":[{"object":"embedding","index":0,"embedding":[1.0]}],"usage":{"prompt_tokens":0,"total_tokens":0}}
            , d);
        }
    };
    const old: Embedder = .{ .ctx = null, .embedFn = Old.embedFn };
    try testing.expectError(error.EmbedFailed, old.embed(arena, &.{"x"}, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message, "too old") != null);
}

test "the discovery file: GhostPen's, with an embedding model, or nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const service = parseDiscovery(arena,
        \\{"version":1,"app":"GhostPen","pid":1,"url":"http://127.0.0.1:8771/",
        \\ "capabilities":{"chat":true,"embeddings":true},"models":{"embeddings":"embeddinggemma-300M-Q8_0"}}
    ).?;
    try testing.expectEqualStrings("http://127.0.0.1:8771", service.url);
    try testing.expectEqualStrings("embeddinggemma-300M-Q8_0", service.model);
    try testing.expectEqual(@as(?Service, null), parseDiscovery(arena,
        \\{"app":"GhostPen","url":"http://127.0.0.1:8771","capabilities":{"embeddings":false}}
    ));
    try testing.expectEqual(@as(?Service, null), parseDiscovery(arena,
        \\{"app":"Other","url":"http://127.0.0.1:1","capabilities":{"embeddings":true}}
    ));
    try testing.expectEqual(@as(?Service, null), parseDiscovery(arena, "not json"));
}

test "a busy service with a non-JSON answer is unavailable, not broken" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    try std.testing.expectError(error.EmbedUnavailable, parseReply(arena_state.allocator(), .service_unavailable, "<html>busy</html>", &diag));
}

test "embedding POST cancels an unanswered request and rejects an oversized answer" {
    const TestServer = struct {
        fn run(io: std.Io, server: *std.Io.net.Server, response: []const u8, cancel: ?*std.atomic.Value(bool)) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var read_buffer: [8192]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            while (!std.mem.eql(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
            _ = try reader.interface.takeByte();
            if (cancel) |flag| flag.store(true, .release);
            if (response.len > 0) {
                var write_buffer: [256]u8 = undefined;
                var writer = stream.writer(io, &write_buffer);
                try writer.interface.writeAll(response);
                try writer.interface.flush();
            }
            _ = try reader.interface.discardRemaining();
        }
    };
    const io = testing.io;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/v1/embeddings", .{server.socket.address.getPort()});
    var payload = [_]u8{120};

    {
        var pending = try io.concurrent(TestServer.run, .{ io, &server, @as([]const u8, ""), @as(?*std.atomic.Value(bool), null) });
        defer _ = pending.cancel(io) catch {};
        const start = std.Io.Clock.awake.now(io).toMilliseconds();
        try testing.expectError(error.EmbeddingTimeout, embedding_http.post(io, testing.allocator, arena, .{ .url = url, .payload = &payload, .timeout_ms = 100, .answer_limit = 16 }));
        try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - start < 1000);
        try pending.await(io);
    }
    {
        var cancel: std.atomic.Value(bool) = .init(false);
        var pending = try io.concurrent(TestServer.run, .{ io, &server, @as([]const u8, ""), &cancel });
        defer _ = pending.cancel(io) catch {};
        const start = std.Io.Clock.awake.now(io).toMilliseconds();
        try testing.expectError(error.IndexStopped, embedding_http.post(io, testing.allocator, arena, .{ .url = url, .payload = &payload, .timeout_ms = 1000, .cancel = &cancel }));
        try testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - start < 1000);
        try pending.await(io);
    }
    {
        const response: []const u8 = "HTTP/1.1 200 OK\r\nContent-Length: 20\r\nConnection: close\r\n\r\n01234567890123456789";
        var pending = try io.concurrent(TestServer.run, .{ io, &server, response, @as(?*std.atomic.Value(bool), null) });
        defer _ = pending.cancel(io) catch {};
        try testing.expectError(error.StreamTooLong, embedding_http.post(io, testing.allocator, arena, .{ .url = url, .payload = &payload, .timeout_ms = 1000, .answer_limit = 16 }));
        try pending.await(io);
    }
}
