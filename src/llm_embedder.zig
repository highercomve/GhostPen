//! Local embeddings and their model identity.
const std = @import("std");
const oriel = @import("oriel");
const c = oriel.llama.c;
const protocol = @import("llm_protocol.zig");

/// A small embedding model (e.g. embeddinggemma-300M) with its own context.
/// Only the reading thread uses it.
pub const Embedder = struct {
    model: *c.llama_model,
    ctx: *c.llama_context,
    vocab: *const c.llama_vocab,
    dim: usize,
    n_ctx: usize,
    /// The file's name without `.gguf`: what /v1/embeddings reports.
    name: []const u8,
    has_encoder: bool,
    /// "sha256:<hex>" of the whole GGUF file, hashed once at load (about a
    /// second for embeddinggemma's 330 MB): what an index pins its vectors
    /// to. "" when the file couldn't be read again.
    digest_buf: [digest_len]u8 = undefined,
    digest_ok: bool = false,

    const digest_len = "sha256:".len + 64;

    /// One embedded text: its vector, how many tokens the text is, and
    /// whether only its first `n_ctx` tokens were read.
    const One = struct { vec: []const f32, tokens: usize, truncated: bool };

    fn digest(self: *const Embedder) []const u8 {
        return if (self.digest_ok) &self.digest_buf else "";
    }

    pub fn load(path: [:0]const u8, gpu: bool, threads: i32) !Embedder {
        var mparams = c.llama_model_default_params();
        mparams.n_gpu_layers = if (gpu) 999 else 0;
        const model = c.llama_model_load_from_file(path.ptr, mparams) orelse return error.ModelLoadFailed;
        errdefer c.llama_model_free(model);
        const n_ctx: u32 = @intCast(@min(@max(c.llama_model_n_ctx_train(model), 512), 2048));
        var cparams = c.llama_context_default_params();
        cparams.n_ctx = n_ctx;
        // Non-causal models need a whole text in one micro-batch.
        cparams.n_batch = n_ctx;
        cparams.n_ubatch = n_ctx;
        cparams.n_threads = threads;
        cparams.n_threads_batch = threads;
        cparams.embeddings = true;
        cparams.no_perf = true;
        const ctx = c.llama_init_from_model(model, cparams) orelse return error.ContextFailed;
        errdefer c.llama_free(ctx);
        if (c.llama_pooling_type(ctx) == c.LLAMA_POOLING_TYPE_NONE) return error.NotAnEmbeddingModel;
        const base = std.fs.path.basename(path);
        var self: Embedder = .{
            .model = model,
            .ctx = ctx,
            .vocab = c.llama_model_get_vocab(model).?,
            .dim = @intCast(c.llama_model_n_embd_out(model)),
            .n_ctx = n_ctx,
            .name = if (std.mem.endsWith(u8, base, ".gguf")) base[0 .. base.len - ".gguf".len] else base,
            .has_encoder = c.llama_model_has_encoder(model),
        };
        if (fileSha256(path)) |hex| {
            self.digest_buf = ("sha256:" ++ hex).*;
            self.digest_ok = true;
        } else |err| {
            std.debug.print("ghostpen-llm: could not hash {s} ({s}); embeddings carry no digest\n", .{ path, @errorName(err) });
        }
        return self;
    }

    pub fn deinit(self: *Embedder) void {
        c.llama_free(self.ctx);
        c.llama_model_free(self.model);
    }

    /// Embed each text (L2-normalized, like llama-server and OpenAI) and protocol.send
    /// them in one line, or an error. Each text's token count, the context
    /// and the model file's digest go with them. A text longer than the
    /// context is embedded from its start only and marked `truncated`, or,
    /// with `reject_overflow`, fails the whole request with an `overflow`
    /// object naming it.
    pub fn embedTexts(self: *Embedder, gpa: std.mem.Allocator, id: u64, texts: []const []const u8, reject_overflow: bool) void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const out = arena.alloc([]const f32, texts.len) catch return protocol.sendError(id, "Out of memory.");
        const tokens = arena.alloc(usize, texts.len) catch return protocol.sendError(id, "Out of memory.");
        const truncated = arena.alloc(bool, texts.len) catch return protocol.sendError(id, "Out of memory.");
        for (texts, 0..) |text, i| {
            const one = self.embedOne(arena, text, reject_overflow, &tokens[i]) catch |err| switch (err) {
                error.OutOfMemory => return protocol.sendError(id, "Out of memory."),
                error.TooLong => return protocol.send(.{
                    .id = id,
                    .@"error" = "A text is longer than the embedding model reads.",
                    .overflow = .{ .index = i, .tokens = tokens[i], .n_ctx = self.n_ctx },
                }),
                else => return protocol.sendError(id, "The embedding model failed on a text."),
            };
            out[i] = one.vec;
            truncated[i] = one.truncated;
        }
        protocol.send(.{ .id = id, .done = true, .embeddings = out, .model = self.name, .tokens = tokens, .truncated = truncated, .n_ctx = self.n_ctx, .digest = self.digest() });
    }

    /// `tokens_out` is set as soon as the text is tokenized (also when the
    /// text is then refused as too long).
    fn embedOne(self: *Embedder, arena: std.mem.Allocator, text: []const u8, reject_overflow: bool, tokens_out: *usize) !One {
        tokens_out.* = 0;
        // Plain text: control-token names in it stay text (parse_special off).
        const n = -c.llama_tokenize(self.vocab, text.ptr, @intCast(text.len), null, 0, true, false);
        var tokens = try arena.alloc(c.llama_token, @intCast(@max(n, 1)));
        const got = c.llama_tokenize(self.vocab, text.ptr, @intCast(text.len), tokens.ptr, @intCast(tokens.len), true, false);
        if (got <= 0) return error.EmptyText;
        const count: usize = @intCast(got);
        tokens_out.* = count;
        const fit = fitTokens(count, self.n_ctx, reject_overflow) orelse return error.TooLong;
        tokens = tokens[0..fit];
        c.llama_memory_clear(c.llama_get_memory(self.ctx), true);
        const batch = c.llama_batch_get_one(tokens.ptr, @intCast(tokens.len));
        const rc = if (self.has_encoder) c.llama_encode(self.ctx, batch) else c.llama_decode(self.ctx, batch);
        if (rc != 0) return error.DecodeFailed;
        const raw = c.llama_get_embeddings_seq(self.ctx, 0) orelse return error.NoEmbeddings;
        const vec = try arena.alloc(f32, self.dim);
        var norm: f64 = 0;
        for (raw[0..self.dim]) |x| norm += @as(f64, x) * @as(f64, x);
        const scale: f32 = if (norm > 0) @floatCast(1.0 / @sqrt(norm)) else 1;
        for (vec, raw[0..self.dim]) |*o, x| o.* = x * scale;
        return .{ .vec = vec, .tokens = count, .truncated = fit < count };
    }
};

/// How many of a text's `count` tokens the embedding model reads with a
/// context of `n_ctx`: all of them when they fit; else its start (what
/// search needs most), or null when the caller wants overflow refused.
fn fitTokens(count: usize, n_ctx: usize, reject_overflow: bool) ?usize {
    if (count <= n_ctx) return count;
    return if (reject_overflow) null else n_ctx;
}

test "an over-long embedding input is cut to the context, or refused when asked" {
    try std.testing.expectEqual(@as(?usize, 12), fitTokens(12, 2048, true));
    try std.testing.expectEqual(@as(?usize, 2048), fitTokens(2048, 2048, true));
    try std.testing.expectEqual(@as(?usize, 2048), fitTokens(2049, 2048, false));
    try std.testing.expectEqual(@as(?usize, null), fitTokens(2049, 2048, true));
}

/// The hex SHA-256 of a whole file, read in 64 KiB pieces.
fn fileSha256(path: []const u8) ![64]u8 {
    var file = try std.Io.Dir.cwd().openFile(protocol.io, path, .{});
    defer file.close(protocol.io);
    var buf: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(protocol.io, &.{});
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const n = reader.interface.readSliceShort(&buf) catch return error.ReadFailed;
        if (n == 0) break;
        sha.update(buf[0..n]);
    }
    return std.fmt.bytesToHex(sha.finalResult(), .lower);
}
