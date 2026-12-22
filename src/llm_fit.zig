//! Model metadata, context sizing, memory measurement, and device placement.
const std = @import("std");
const oriel = @import("oriel");
const c = oriel.llama.c;
const protocol = @import("llm_protocol.zig");
const gguf = @import("gguf_context.zig");

pub const Options = struct {
    model: [:0]const u8,
    mmproj: ?[:0]const u8 = null,
    embed_model: ?[:0]const u8 = null,
    ctx: u32 = 8192,
    cpu: bool = false,
    /// KV cache precision: q4_0 holds ~4x the context of f16 in the same
    /// memory, at some quality cost; q8_0 (GhostReel's default) about 2x.
    kv_type: c.ggml_type = c.GGML_TYPE_Q8_0,
    flash_attn: c.llama_flash_attn_type = c.LLAMA_FLASH_ATTN_TYPE_AUTO,
    /// MoE models: the percentage of blocks whose expert weights load into
    /// system RAM (0: all on the GPU; 100: every expert); attention stays on
    /// the GPU.
    moe_pct: u8 = 0,
    /// The shortest context the planner may shorten `ctx` to so the model
    /// fits on the GPU (`--min-ctx`; at least `min_fit_ctx`).
    min_ctx: u32 = 0,
    /// llama.cpp's op offload: prompt batches run the system-RAM experts'
    /// matmuls on the GPU, through a staging buffer the size of several
    /// blocks' experts. The plan turns it off for looped models (`planLooped`).
    op_offload: bool = true,
};

/// Prompt batch and micro-batch (llama.cpp's -b / -ub): the batch also
/// sizes the logits buffer; the micro-batch drives prompt eval speed (2048
/// is ~3x faster than 512) and the compute buffer's size. They shrink when
/// that is what stands between the model and all its layers on the GPU:
/// the prompt is paid once, but a split model pays the CPU/GPU boundary on
/// every generated token.
pub const Batches = struct {
    batch: u32 = 2048,
    ubatch: u32 = 2048,
    /// llama.cpp's defaults (-b 2048 -ub 512): half the compute buffers.
    const ub512: Batches = .{ .batch = 2048, .ubatch = 512 };
    /// And a small logits buffer too (2048 entries of a 250k vocabulary
    /// are ~2 GB on their own).
    const small: Batches = .{ .batch = 512, .ubatch = 512 };
};
/// The expert tensors of one MoE block (`std::regex_search`ed against the
/// tensor name; llama.cpp's LLM_FFN_EXPS_REGEX).
const ffn_exps_regex = "\\.ffn_(up|down|gate|gate_up)_(ch|)exps";

/// A model's geometry from its file's metadata (nothing loaded): what the
/// fallback estimate (`estimate`) sizes a load from.
const ModelMeta = struct {
    layers: i32 = 0,
    /// The weights a load puts on the GPU: the file without the token
    /// embeddings, which llama.cpp always keeps in system RAM (a model
    /// whose output layer reuses them still has a GPU copy of those).
    weights_gpu: u64 = 0,
    /// K and V elements per token of the widest full-attention layer: the
    /// flash-attention scratch in the compute buffers scales with it.
    attn_width: u64 = 0,
    /// The recurrent layers' state (hybrid models: Qwen3.5's gated delta
    /// net), whatever the context: llama.cpp's conv and SSM states in f32.
    recurrent_bytes: u64 = 0,
    /// KV-cache bytes per context token of the layers that cache the whole
    /// context (K and V, this model's geometry and the configured KV
    /// precision).
    kv_per_token: u64 = 0,
    /// The same for the sliding-window layers (Gemma), which cache only the
    /// last `swa_window` tokens however long the context: `kvBytes`.
    kv_swa_per_token: u64 = 0,
    swa_window: u32 = 0,
    /// Vocabulary size: the logits buffer is n_batch entries of it.
    vocab: u32 = 0,
    /// A MoE model (`{arch}.expert_count` in the metadata; its expert
    /// tensors are the `.ffn_*_exps` ones the MoE overrides target). 0 when
    /// dense: there is nothing to hold back, so the whole plan rests on the
    /// layer count alone.
    experts: i32 = 0,
};

/// Layer count, KV size and weights from the file's metadata (a vocab-only
/// load, and the header for what llama.cpp's metadata strings leave out).
fn modelMeta(opts: Options) ModelMeta {
    var p = c.llama_model_default_params();
    p.vocab_only = true;
    p.n_gpu_layers = 0;
    const m = c.llama_model_load_from_file(opts.model.ptr, p) orelse return .{};
    defer c.llama_model_free(m);
    var out: ModelMeta = .{};
    var arch: [64]u8 = undefined;
    const n = c.llama_model_meta_val_str(m, "general.architecture", &arch, arch.len);
    if (n <= 0) return out;
    out.layers = metaInt(m, "{s}.block_count", arch[0..@intCast(n)]);
    // Not a GGUF key on every model: the vocab-only load still has it.
    if (c.llama_model_get_vocab(m)) |v| {
        out.vocab = @intCast(@max(c.llama_vocab_n_tokens(v), 0));
    }
    // A MoE model (`{arch}.expert_count`; its expert tensors are the
    // `.ffn_*_exps` ones the MoE hold-back targets). 0 when dense: no
    // expert tensor exists, so a hold-back plan would be a no-op that
    // still forces every layer onto the GPU.
    out.experts = metaInt(m, "{s}.expert_count", arch[0..@intCast(n)]);
    const a = arch[0..@intCast(n)];
    // Per layer where the model varies them (Gemma 4: `[8, 8, 8, 8, 8, 1,
    // …]` KV heads and which layers slide), a single number otherwise.
    // Arrays from the file's header: llama.cpp's metadata strings skip
    // them, and Gemma 4's KV cache was estimated at 0 bytes.
    var heads: [max_kv_layers]u32 = undefined;
    var swa_ints: [max_kv_layers]u32 = undefined;
    var swa: [max_kv_layers]bool = undefined;
    var key: [128]u8 = undefined;
    const heads_key = std.fmt.bufPrint(&key, "{s}.attention.head_count_kv", .{a}) catch return out;
    const heads_kv = gguf.Header.ints(protocol.io, opts.model, heads_key, &heads);
    const swa_key = std.fmt.bufPrint(&key, "{s}.attention.sliding_window_pattern", .{a}) catch return out;
    const swa_read = gguf.Header.ints(protocol.io, opts.model, swa_key, &swa_ints);
    // A single number there is a period, not a per-layer list.
    const swa_n = if (swa_read.len > 1) swa_read.len else 0;
    for (swa_read[0..swa_n], 0..) |v, i| swa[i] = v != 0;
    const geometry: KvGeometry = .{
        .layers = @intCast(@max(out.layers, 0)),
        .heads_kv = heads_kv,
        .key_len = @intCast(@max(metaInt(m, "{s}.attention.key_length", a), 0)),
        .value_len = @intCast(@max(metaInt(m, "{s}.attention.value_length", a), 0)),
        .key_len_swa = @intCast(@max(metaInt(m, "{s}.attention.key_length_swa", a), 0)),
        .value_len_swa = @intCast(@max(metaInt(m, "{s}.attention.value_length_swa", a), 0)),
        .head_dim = headDim(m, a),
        .swa = swa[0..swa_n],
        .swa_window = @intCast(@max(metaInt(m, "{s}.attention.sliding_window", a), 0)),
        .full_interval = @intCast(@max(metaInt(m, "{s}.full_attention_interval", a), 1)),
    };
    const elems = geometry.elems();
    out.kv_per_token = kvElemBytes(elems.full, opts.kv_type);
    out.kv_swa_per_token = kvElemBytes(elems.swa, opts.kv_type);
    out.swa_window = if (elems.swa > 0) geometry.swa_window else 0;
    out.attn_width = elems.widest;
    if (geometry.full_interval > 1 and out.layers > 0) {
        const recurrent: u64 = @intCast(out.layers - @divTrunc(out.layers, @as(i32, @intCast(geometry.full_interval))));
        const conv: u64 = @intCast(@max(metaInt(m, "{s}.ssm.conv_kernel", a), 1));
        const state: u64 = @intCast(@max(metaInt(m, "{s}.ssm.state_size", a), 0));
        const inner: u64 = @intCast(@max(metaInt(m, "{s}.ssm.inner_size", a), 0));
        const groups: u64 = @intCast(@max(metaInt(m, "{s}.ssm.group_count", a), 0));
        out.recurrent_bytes = recurrent * 4 * ((conv - 1) * (inner + 2 * groups * state) + state * inner);
    }
    const file_size = (std.Io.Dir.cwd().statFile(protocol.io, opts.model, .{}) catch return out).size;
    const embd = tensorBytes(opts.model, "token_embd.weight");
    const tied = gguf.Header.tensor(protocol.io, opts.model, "output.weight") == null;
    out.weights_gpu = file_size -| embd + if (tied) embd else 0;
    return out;
}

/// The bytes of tensor `name` in the file (0 when absent).
fn tensorBytes(path: []const u8, name: []const u8) u64 {
    const t = gguf.Header.tensor(protocol.io, path, name) orelse return 0;
    if (t.type >= c.GGML_TYPE_COUNT) return 0;
    const ty: c.ggml_type = @intCast(t.type);
    const block: u64 = @intCast(@max(c.ggml_blck_size(ty), 1));
    return t.elements / block * @as(u64, c.ggml_type_size(ty));
}

/// The head size when the metadata has no `key_length`: the embedding
/// width over the attention heads (0 when unknown).
fn headDim(m: *c.llama_model, arch: []const u8) u32 {
    const n_embd = metaInt(m, "{s}.embedding_length", arch);
    const n_heads = metaInt(m, "{s}.attention.head_count", arch);
    if (n_embd <= 0 or n_heads <= 0) return 0;
    return @intCast(@divTrunc(n_embd, n_heads));
}

/// Bytes for `elems` KV elements at precision `kv_type`: q8_0 is 34 bytes
/// a block of 32, so the size per element isn't a whole number.
fn kvElemBytes(elems: u64, kv_type: c.ggml_type) u64 {
    const block: u64 = @intCast(c.ggml_blck_size(kv_type));
    return elems * @as(u64, c.ggml_type_size(kv_type)) / @max(block, 1);
}

/// The KV cache a context of `ctx` tokens needs, with prompt micro-batches
/// of `ubatch`: the full-attention layers hold every token, the
/// sliding-window ones the window plus one micro-batch (llama.cpp's SWA
/// cache), never more than the context.
fn kvBytes(meta: ModelMeta, ctx: u32, ubatch: u32) u64 {
    const swa_tokens: u64 = @min(@as(u64, ctx), @as(u64, meta.swa_window) + ubatch);
    return @as(u64, ctx) * meta.kv_per_token + swa_tokens * meta.kv_swa_per_token;
}

/// Layers whose geometry is read per layer; a model with more uses the
/// first entry's value for the rest.
const max_kv_layers = 256;

/// A model's attention geometry from its metadata: what its KV cache holds
/// per token.
const KvGeometry = struct {
    layers: usize,
    /// KV heads: one per layer, or a single value for every layer.
    heads_kv: []const u32,
    /// K and V sizes per head (0: `head_dim`), and the sliding-window
    /// layers' own when they differ (0: the same).
    key_len: u32 = 0,
    value_len: u32 = 0,
    key_len_swa: u32 = 0,
    value_len_swa: u32 = 0,
    head_dim: u32 = 0,
    /// Per layer: whether it slides (caches only `swa_window` tokens).
    /// Empty: no layer does.
    swa: []const bool = &.{},
    swa_window: u32 = 0,
    /// Hybrid models (Qwen3.5): one attention layer every this many blocks,
    /// the rest recurrent with no KV cache.
    full_interval: u32 = 1,

    /// KV elements per token: the full-attention layers' and the
    /// sliding-window layers'.
    fn elems(g: KvGeometry) struct { full: u64, swa: u64, widest: u64 } {
        var full: u64 = 0;
        var swa: u64 = 0;
        var widest: u64 = 0;
        if (g.heads_kv.len == 0) return .{ .full = 0, .swa = 0, .widest = 0 };
        for (0..g.layers) |i| {
            // llama.cpp marks every layer but each `full_interval`th
            // recurrent: they hold a state, not a cache.
            if (g.full_interval > 1 and (i + 1) % g.full_interval != 0) continue;
            const heads: u64 = g.heads_kv[if (i < g.heads_kv.len) i else 0];
            const slides = g.swa_window > 0 and i < g.swa.len and g.swa[i];
            const k: u64 = pick(if (slides) g.key_len_swa else 0, g.key_len, g.head_dim);
            const v: u64 = pick(if (slides) g.value_len_swa else 0, g.value_len, k);
            const n = heads * (k + v);
            if (slides) swa += n else {
                full += n;
                widest = @max(widest, n);
            }
        }
        return .{ .full = full, .swa = swa, .widest = widest };
    }

    /// The first non-zero size.
    fn pick(a: u64, b: u64, fallback: u64) u64 {
        return if (a != 0) a else if (b != 0) b else fallback;
    }
};

/// `[8, 8, 1]` or `8` (llama.cpp's text for an array or a number) into
/// `out`; the values read (empty when none parse).
pub fn parseInts(text: []const u8, out: []u32) []const u32 {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, "[], ");
    while (it.next()) |t| {
        if (n == out.len) break;
        out[n] = std.fmt.parseInt(u32, t, 10) catch return out[0..0];
        n += 1;
    }
    return out[0..n];
}

/// One `<arch>.<key>` integer from the model's metadata (0 when absent).
fn metaInt(m: *c.llama_model, comptime fmt: []const u8, arch: []const u8) i32 {
    var key: [96]u8 = undefined;
    const k = std.fmt.bufPrintZ(&key, fmt, .{arch}) catch return 0;
    var val: [32]u8 = undefined;
    const v = c.llama_model_meta_val_str(m, k.ptr, &val, val.len);
    if (v <= 0) return 0;
    return std.fmt.parseInt(i32, val[0..@intCast(v)], 10) catch 0;
}

test "KV geometry: Gemma 4's sliding-window layers cache only the window" {
    // highllama-gemma4-12b-agentic's metadata: 48 layers, five sliding then
    // one full, 8 KV heads of 256 when sliding, 1 of 512 when full.
    var heads: [48]u32 = undefined;
    var swa: [48]bool = undefined;
    for (0..48) |i| {
        const full = i % 6 == 5;
        heads[i] = if (full) 1 else 8;
        swa[i] = !full;
    }
    const g: KvGeometry = .{
        .layers = 48,
        .heads_kv = &heads,
        .key_len = 512,
        .value_len = 512,
        .key_len_swa = 256,
        .value_len_swa = 256,
        .swa = &swa,
        .swa_window = 1024,
    };
    const e = g.elems();
    try std.testing.expectEqual(@as(u64, 8 * 1 * (512 + 512)), e.full);
    try std.testing.expectEqual(@as(u64, 40 * 8 * (256 + 256)), e.swa);
    // At 128k tokens in q8_0 (34 bytes a block of 32) and micro-batches of
    // 512: 1,088 MiB for the full layers and 255 MiB for the sliding ones,
    // about 1.3 GiB. Read as a single number, the per-layer KV head
    // list failed to parse and the estimate was 0; counting every layer at
    // the full context would have been ~22 GiB.
    const meta: ModelMeta = .{ .layers = 48, .kv_per_token = e.full * 34 / 32, .kv_swa_per_token = e.swa * 34 / 32, .swa_window = 1024 };
    const kv = kvBytes(meta, 131072, 512);
    try std.testing.expect(kv > 1300 << 20 and kv < 1400 << 20);
    // A context shorter than the window: the sliding layers hold all of it.
    try std.testing.expectEqual(@as(u64, 100) * (meta.kv_per_token + meta.kv_swa_per_token), kvBytes(meta, 100, 512));
}

test "KV geometry: a single KV head count and a hybrid model" {
    const one = [_]u32{8};
    // Dense, 32 layers of 8 heads of 128 (no value_length: K's size).
    const dense: KvGeometry = .{ .layers = 32, .heads_kv = &one, .key_len = 128 };
    try std.testing.expectEqual(@as(u64, 32 * 8 * 256), dense.elems().full);
    // Qwen3.5-style hybrid: one attention layer in four caches.
    const hybrid: KvGeometry = .{ .layers = 32, .heads_kv = &one, .key_len = 128, .full_interval = 4 };
    try std.testing.expectEqual(@as(u64, 8 * 8 * 256), hybrid.elems().full);
    try std.testing.expectEqual(@as(u64, 0), hybrid.elems().swa);
}

test "context lists parse (--measure-ctx)" {
    var ints: [8]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 8, 8, 1 }, parseInts("[8, 8, 1]", &ints));
    try std.testing.expectEqualSlices(u32, &.{8}, parseInts("8", &ints));
    try std.testing.expectEqual(@as(usize, 0), parseInts("", &ints).len);
    try std.testing.expectEqual(@as(usize, 0), parseInts("[8, x]", &ints).len);
}

pub const default_measure_ctxs = [_]u32{ 65536, 131072, 262144 };

/// llama.cpp's accounting of a context and its model (src/llm_memory.cpp).
const LlmMemory = extern struct {
    gpu_model: u64,
    gpu_context: u64,
    gpu_compute: u64,
    host_model: u64,
    host_context: u64,
    host_compute: u64,
};
extern fn ghostpen_llm_memory_breakdown(ctx: *const c.llama_context, out: *LlmMemory) bool;

/// `--measure`: the planner's estimate beside what llama.cpp would really
/// take, every layer on the GPU, for each context in `ctxs` and each prompt
/// batch step the planner tries. One JSON line each; 0 unless the model
/// can't be read.
pub fn measure(opts: Options, gpus: usize, threads: i32, ctxs: []const u32) u8 {
    const file = std.Io.Dir.cwd().statFile(protocol.io, opts.model, .{}) catch |err| {
        protocol.send(.{ .model = std.fs.path.basename(opts.model), .@"error" = @errorName(err) });
        return 1;
    };
    const meta = modelMeta(opts);
    var mparams = c.llama_model_default_params();
    mparams.n_gpu_layers = if (gpus > 0) 999 else 0;
    mparams.no_alloc = true;
    mparams.load_mode = c.LLAMA_LOAD_MODE_NONE;
    const model = c.llama_model_load_from_file(opts.model.ptr, mparams) orelse {
        protocol.send(.{ .model = std.fs.path.basename(opts.model), .@"error" = "could not load the model" });
        return 1;
    };
    defer c.llama_model_free(model);
    const trained: u32 = @intCast(@max(c.llama_model_n_ctx_train(model), 512));
    var free: usize = 0;
    var total: usize = 0;
    for (0..c.ggml_backend_dev_count()) |i| {
        const dev = c.ggml_backend_dev_get(i) orelse continue;
        if (c.ggml_backend_dev_type(dev) != c.GGML_BACKEND_DEVICE_TYPE_GPU) continue;
        c.ggml_backend_dev_memory(dev, &free, &total);
        break;
    }
    for (ctxs) |want| for ([_]Batches{ .{}, Batches.ub512, Batches.small }) |batches| {
        // As `createContext` loads it: capped at the trained context. The
        // estimate sees what GhostPen asks for.
        const n_ctx = @max(@min(want, trained), 512);
        const ctx = c.llama_init_from_model(model, contextParams(opts, n_ctx, batches, threads)) orelse {
            protocol.send(.{ .model = std.fs.path.basename(opts.model), .ctx = want, .batch = batches.batch, .ubatch = batches.ubatch, .@"error" = "could not create the context" });
            continue;
        };
        defer c.llama_free(ctx);
        var mem: LlmMemory = undefined;
        if (!ghostpen_llm_memory_breakdown(ctx, &mem)) {
            protocol.send(.{ .model = std.fs.path.basename(opts.model), .ctx = want, .batch = batches.batch, .ubatch = batches.ubatch, .@"error" = "no memory breakdown" });
            continue;
        }
        const est = estimate(meta, want, batches);
        protocol.send(.{
            .model = std.fs.path.basename(opts.model),
            .path = opts.model,
            .file_bytes = file.size,
            .meta = meta,
            .ctx = want,
            .ctx_loaded = c.llama_n_ctx(ctx),
            .ctx_train = trained,
            .batch = batches.batch,
            .ubatch = batches.ubatch,
            .gpu_free = free,
            .gpu_total = total,
            .est = .{ .weights = est.weights, .kv = est.kv, .compute = est.compute, .total = est.total() },
            .real = mem,
            .real_gpu = mem.gpu_model + mem.gpu_context + mem.gpu_compute,
        });
    };
    // What the planner does with the GPU memory free now.
    if (gpus > 0) for (ctxs) |want| {
        var o = opts;
        o.ctx = want;
        const p = planLoad(o, gpus, 0);
        protocol.send(.{ .model = std.fs.path.basename(opts.model), .ctx = want, .plan = .{
            .ctx = p.ctx,
            .ngl = p.ngl,
            .layers = p.layers,
            .batch = p.batches.batch,
            .ubatch = p.batches.ubatch,
            .n_overrides = p.n_overrides,
            .need = p.need,
            .free = p.free,
        } });
    };
    return 0;
}

/// What a load takes on the GPU by the model's metadata alone: the
/// fallback when llama.cpp can't measure it (`planLoad`). The weights
/// without the token embeddings (they stay in system RAM), the KV cache at
/// this model's geometry and the configured precision, and the compute
/// buffers: the logits of a micro-batch (micro-batch × vocabulary floats)
/// or flash attention's f16 copy of a layer's K and V, whichever is larger
/// (they take turns in the same memory), the attention mask (micro-batch ×
/// context halves) and the rest. The logits of a whole batch (`n_batch`)
/// are in system RAM, not here.
/// Checked against llama.cpp's own accounting of real models
/// (src/fixtures/estimator.jsonl).
const Estimate = struct {
    weights: u64,
    kv: u64,
    compute: u64,

    fn total(e: Estimate) u64 {
        return e.weights + e.kv + e.compute;
    }
};

fn estimate(meta: ModelMeta, ctx: u32, batches: Batches) Estimate {
    const ub: u64 = batches.ubatch;
    return .{
        .weights = meta.weights_gpu,
        .kv = kvBytes(meta, ctx, batches.ubatch) + meta.recurrent_bytes,
        .compute = @max(ub * meta.vocab * 4, @as(u64, ctx) * meta.attn_width * 2) + @as(u64, ctx) * ub * 2 + estimate_base,
    };
}

/// The compute buffers' part that depends on neither the context nor the
/// vocabulary.
const estimate_base: u64 = 192 << 20;

test "the GPU estimate against llama.cpp's accounting of real models" {
    // src/fixtures/estimator.jsonl: local models at 64k, 128k and 256k with
    // each prompt-batch step, measured by scripts/estimator-check.sh
    // (UPDATE_FIXTURE=1) as llama.cpp's CUDA backend sizes a load with every
    // layer on the GPU. The estimate reads each model's own metadata, so the
    // models must be on this machine (under the home directory, where the
    // fixture names them); the others are skipped, all of them in CI.
    //
    // An estimate under the real size plans a load that runs out of memory;
    // one far over it moves layers to the CPU that fit on the GPU, and every
    // generated token pays for it (Qwen3.5 9B: 65 tok/s on the GPU, 20 split).
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.SkipZigTest);
    const gpa = std.testing.allocator;
    protocol.io = std.testing.io; // modelMeta reads the files
    c.llama_log_set(quietLog, null);
    c.llama_backend_init();
    defer c.llama_backend_free();

    const Row = struct { path: []const u8, ctx: u32, batch: u32, ubatch: u32, real_gpu: u64 };
    var checked: usize = 0;
    var failures: usize = 0;
    var meta_path: []u8 = &.{};
    defer gpa.free(meta_path);
    var meta: ModelMeta = .{};
    var lines = std.mem.tokenizeScalar(u8, @embedFile("fixtures/estimator.jsonl"), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(Row, gpa, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const r = parsed.value;
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ home, r.path }, 0);
        defer gpa.free(path);
        if (std.c.access(path, std.c.F_OK) != 0) continue;
        // The rows of one model are together: read its metadata once.
        if (!std.mem.eql(u8, meta_path, path)) {
            meta = modelMeta(.{ .model = path });
            gpa.free(meta_path);
            meta_path = try gpa.dupe(u8, path);
        }
        const est = estimate(meta, r.ctx, .{ .batch = r.batch, .ubatch = r.ubatch }).total();
        // At most 10% or 512 MiB over: room for what llama.cpp's accounting
        // leaves out (the CUDA context, fragmentation).
        const slack = @max(r.real_gpu / 10, 512 << 20);
        checked += 1;
        if (est >= r.real_gpu and est <= r.real_gpu + slack) continue;
        failures += 1;
        std.debug.print("{s} at {d}k, batches {d}/{d}: estimated {d} MiB, llama.cpp {d} MiB ({s})\n", .{
            std.fs.path.basename(r.path),                                             r.ctx / 1024, r.batch, r.ubatch, est >> 20, r.real_gpu >> 20,
            if (est < r.real_gpu) "under: out of memory" else "over: needless split",
        });
    }
    if (checked == 0) return error.SkipZigTest;
    if (failures > 0) std.debug.print("{d} of {d} estimates off\n", .{ failures, checked });
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn quietLog(_: c.ggml_log_level, _: [*c]const u8, _: ?*anyopaque) callconv(.c) void {}

/// Room left free on the GPU past what llama.cpp counts for a load: the
/// GPU runtime's own allocations (cuBLAS's workspace, …) and fragmentation.
const gpu_margin: u64 = 512 << 20;

/// The shortest context the planner shortens a long one to so the whole
/// model fits on the GPU, before it moves layers to the CPU instead: a split
/// model pays the CPU's speed on every token (Qwen3.5 9B on an RTX 4070:
/// 65 tok/s on the GPU, 20 with a third of its layers on the CPU), while
/// few requests fill a long context.
const min_fit_ctx: u32 = 32768;

/// The prompt batches the planner tries, fastest first: the micro-batch
/// drives prompt speed and the compute buffers.
const batch_ladder = [_]Batches{ .{}, Batches.ub512, Batches.small };

/// How a load uses the GPU (`planLoad`).
pub const Plan = struct {
    /// The context to create: the one asked for, or shorter so the whole
    /// model fits on the GPU.
    ctx: u32,
    batches: Batches = Batches.small,
    /// 999: every layer.
    ngl: i32,
    /// Tensors kept in system RAM (`tensor_buft_overrides`, null-terminated;
    /// null: none): llama.cpp's fit puts MoE experts, or the feed-forward
    /// weights of the last GPU layer, there.
    overrides: ?[*]const c.llama_model_tensor_buft_override = null,
    n_overrides: usize = 0,
    /// The model's blocks and experts (0: dense), for the MoE setting.
    layers: i32 = 0,
    experts: i32 = 0,
    /// GPU bytes llama.cpp counts for the load (0: estimated) and free.
    need: u64 = 0,
    free: u64 = 0,
    /// The blocks in the file (`layers` counts a looped model's passes).
    blocks: usize = 0,
    op_offload: bool = true,
};

/// llama.cpp's fit (src/llm_memory.cpp).
extern fn ghostpen_llm_fit(path: [*:0]const u8, mparams: *c.llama_model_params, cparams: *c.llama_context_params, overrides: [*]c.llama_model_tensor_buft_override, margin: u64) c_int;

/// The fit's overrides: they must live through the load (their patterns are
/// llama.cpp's own static strings).
var fit_overrides: []c.llama_model_tensor_buft_override = &.{};

/// Free memory on the GPUs (0 when unknown).
fn gpuFree() u64 {
    var sum: u64 = 0;
    for (0..c.ggml_backend_dev_count()) |i| {
        const dev = c.ggml_backend_dev_get(i) orelse continue;
        if (c.ggml_backend_dev_type(dev) != c.GGML_BACKEND_DEVICE_TYPE_GPU) continue;
        var free: usize = 0;
        var total: usize = 0;
        c.ggml_backend_dev_memory(dev, &free, &total);
        sum += free;
    }
    return sum;
}

/// The plan for the free memory right now, measured: llama.cpp sizes a dry
/// run of the load (the model loaded `no_alloc`, nothing allocated) with
/// every layer on the GPU, at the context asked for and each batch step;
/// the first that fits wins. Too big: the context is halved down to
/// `min_fit_ctx` while that lets the whole model fit. Still too big:
/// llama.cpp's fit (llama-server's --fit) splits it at the context asked
/// for — the split costs most of the speed whatever the context. `extra`:
/// what else goes on the GPU with it (the vision projector, the embedding
/// model).
pub fn planLoad(opts: Options, gpus: usize, extra: u64) Plan {
    if (gpus == 0) return .{ .ctx = opts.ctx, .ngl = 0 };
    const free = gpuFree();
    if (free == 0) return .{ .ctx = opts.ctx, .ngl = 999 }; // unknown: try, then back off
    const room = free -| (gpu_margin + extra);
    var mp = c.llama_model_default_params();
    mp.n_gpu_layers = 999;
    mp.no_alloc = true;
    mp.load_mode = c.LLAMA_LOAD_MODE_NONE;
    const dry = c.llama_model_load_from_file(opts.model.ptr, mp) orelse return planEstimated(opts, free, room);
    defer c.llama_model_free(dry);
    const trained: u32 = @intCast(@max(c.llama_model_n_ctx_train(dry), 512));
    const want = @max(@min(opts.ctx, trained), 512);
    const floor = @min(want, @max(min_fit_ctx, opts.min_ctx));
    const layers = c.llama_model_n_layer(dry);
    var arch: [64]u8 = undefined;
    const n = c.llama_model_meta_val_str(dry, "general.architecture", &arch, arch.len);
    const arch_name = if (n > 0) arch[0..@intCast(n)] else "";
    const experts = if (n > 0) metaInt(dry, "{s}.expert_count", arch_name) else 0;
    const block_count = if (n > 0) metaInt(dry, "{s}.block_count", arch_name) else 0;
    const blocks: usize = @intCast(if (block_count > 0) block_count else @max(layers, 0));
    var n_ctx = want;
    while (true) : (n_ctx = @max(n_ctx / 2, floor)) {
        for (batch_ladder) |b| {
            const need = dryRunGpu(dry, opts, n_ctx, b) orelse return planEstimated(opts, free, room);
            if (need <= room) return .{ .ctx = n_ctx, .batches = b, .ngl = 999, .layers = layers, .experts = experts, .need = need, .free = free, .blocks = blocks };
        }
        if (n_ctx <= floor) break;
    }
    if (experts != 0 and n > 0) {
        if (loopOf(dry, arch_name, blocks)) |loop| {
            if (planLooped(dry, opts, want, room, blocks, loop)) |p| {
                var looped = p;
                looped.layers = layers;
                looped.experts = experts;
                looped.free = free;
                return looped;
            }
        }
    }
    var split = planFit(opts, want, extra) orelse planEstimated(opts, free, room);
    // The fit counts the output layer too.
    if (split.ngl >= layers) split.ngl = 999;
    split.layers = layers;
    split.experts = experts;
    split.free = free;
    split.blocks = blocks;
    return split;
}

/// A looped model's blocks: those in [start, end) run `count` times per
/// token (Inkling 2: 6..18, three times).
const Loop = struct { start: usize, end: usize, count: usize };

fn loopOf(dry: *c.llama_model, arch: []const u8, blocks: usize) ?Loop {
    const count = metaInt(dry, "{s}.loop.count", arch);
    const start = metaInt(dry, "{s}.loop.start", arch);
    const end = metaInt(dry, "{s}.loop.end", arch);
    if (count < 2 or start < 0 or end <= start or @as(usize, @intCast(end)) > blocks) return null;
    return .{ .start = @intCast(start), .end = @intCast(end), .count = @intCast(count) };
}

/// The bytes of each block's experts (src/llm_memory.cpp).
extern fn ghostpen_llm_expert_bytes(path: [*:0]const u8, out: [*]u64, n: usize) bool;

/// A looped MoE model too big for the GPU. Its looped blocks' experts are
/// read once per pass, `count` times per token: from system RAM that is
/// what generation waits on, and llama.cpp's fit keeps every expert there
/// (with op offload, moving experts to system RAM frees no GPU memory: its
/// staging copies them back). So this plan places them itself, the looped
/// blocks' experts on the GPU first (`moe_order`): with op offload when a
/// split fits with it (measured), else without it (prompts slower, a long
/// context's). Inkling 2 Mini on a 12 GB card, 8k context: 21 → ~33 tok/s
/// generating and 353 → ~700 tok/s reading prompts; at 131k (no op offload)
/// ~30 and ~100. Null when llama.cpp can't size the load or not even the
/// model without its experts fits.
fn planLooped(dry: *c.llama_model, opts: Options, want: u32, room: u64, blocks: usize, loop: Loop) ?Plan {
    if (blocks == 0 or blocks > moe_order.len) return null;
    var bytes: [128]u64 = undefined;
    if (!ghostpen_llm_expert_bytes(opts.model.ptr, &bytes, blocks)) return null;
    var experts_total: u64 = 0;
    for (bytes[0..blocks]) |b| experts_total += b;
    if (experts_total == 0) return null;
    // The load with every weight on the GPU, without op offload: less the
    // experts, what the model needs there whatever goes to system RAM.
    var no_offload = opts;
    no_offload.op_offload = false;
    const all = dryRunGpu(dry, no_offload, want, Batches.small) orelse return null;
    const base = all -| experts_total;
    if (base >= room) return null;
    orderLoopExperts(blocks, loop);
    // Without op offload: the GPU keeps the order's tail (the looped blocks
    // first) while it fits.
    var left = room - base;
    var n_ram: usize = blocks;
    while (n_ram > 0 and bytes[moe_order[n_ram - 1]] <= left) {
        left -= bytes[moe_order[n_ram - 1]];
        n_ram -= 1;
    }
    // With op offload (prompts ~4x faster) its staging copies the experts in
    // system RAM, so the GPU's total stops falling past some split: measured
    // (no_alloc dry runs), the fewest blocks in system RAM that fit, when any
    // does.
    var op_offload = false;
    var with_offload = opts;
    with_offload.op_offload = true;
    if (dryRunSplit(with_offload, want, blocks)) |need_all| if (need_all <= room) {
        var lo = n_ram;
        var hi = blocks; // fits
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const need = dryRunSplit(with_offload, want, mid) orelse break;
            if (need <= room) hi = mid else lo = mid + 1;
        }
        n_ram = hi;
        op_offload = true;
    };
    const written = writeMoeOverrides(&looped_patterns, &looped_overrides, n_ram);
    std.debug.print("ghostpen-llm: a looped model (blocks {d}-{d}, {d} passes): the experts of {d} of {d} blocks in system RAM, looped blocks' on the GPU first, op offload {s}\n", .{ loop.start, loop.end - 1, loop.count, written, blocks, if (op_offload) "on" else "off (it doesn't fit)" });
    return .{
        .ctx = want,
        .ngl = 999,
        .overrides = if (written > 0) &looped_overrides else null,
        .n_overrides = written,
        .blocks = blocks,
        .op_offload = op_offload,
    };
}

fn orderLoopExperts(blocks: usize, loop: Loop) void {
    // The order blocks' experts go to system RAM in: the others, then the
    // looped ones (each group from the last block back).
    var i: usize = 0;
    for ([_]bool{ false, true }) |looped| {
        var b = blocks;
        while (b > 0) {
            b -= 1;
            if ((b >= loop.start and b < loop.end) != looped) continue;
            moe_order[i] = @intCast(b);
            i += 1;
        }
    }
    moe_blocks = blocks;
}

/// The GPU bytes of a dry run (no_alloc) with the experts of `n_ram`
/// blocks in system RAM (`moe_order`), or null when llama.cpp can't size it.
fn dryRunSplit(opts: Options, n_ctx: u32, n_ram: usize) ?u64 {
    _ = writeMoeOverrides(&dry_patterns, &dry_overrides, n_ram);
    var mp = c.llama_model_default_params();
    mp.n_gpu_layers = 999;
    mp.no_alloc = true;
    mp.load_mode = c.LLAMA_LOAD_MODE_NONE;
    if (n_ram > 0) mp.tensor_buft_overrides = &dry_overrides;
    const dry = c.llama_model_load_from_file(opts.model.ptr, mp) orelse return null;
    defer c.llama_model_free(dry);
    return dryRunGpu(dry, opts, n_ctx, Batches.small);
}

var dry_patterns: [128][96]u8 = undefined;
var dry_overrides: [129]c.llama_model_tensor_buft_override = undefined;

/// The looped plan's overrides: they must live through the load.
var looped_patterns: [128][96]u8 = undefined;
var looped_overrides: [129]c.llama_model_tensor_buft_override = undefined;

/// The GPU bytes of a dry-run context on `model` (loaded `no_alloc`), or
/// null when llama.cpp can't size it.
fn dryRunGpu(model: *c.llama_model, opts: Options, n_ctx: u32, batches: Batches) ?u64 {
    const ctx = c.llama_init_from_model(model, contextParams(opts, n_ctx, batches, 1)) orelse return null;
    defer c.llama_free(ctx);
    var mem: LlmMemory = undefined;
    if (!ghostpen_llm_memory_breakdown(ctx, &mem)) return null;
    return mem.gpu_model + mem.gpu_context + mem.gpu_compute;
}

/// llama.cpp's split for a model too big for the GPU, at `n_ctx` with the
/// small batches; null when it can't fit one.
fn planFit(opts: Options, n_ctx: u32, extra: u64) ?Plan {
    if (fit_overrides.len == 0) {
        fit_overrides = std.heap.page_allocator.alloc(c.llama_model_tensor_buft_override, c.llama_max_tensor_buft_overrides()) catch return null;
    }
    fit_overrides[0] = .{ .pattern = null, .buft = null };
    var mp = c.llama_model_default_params();
    var cp = contextParams(opts, n_ctx, Batches.small, 1);
    if (ghostpen_llm_fit(opts.model.ptr, &mp, &cp, fit_overrides.ptr, gpu_margin + extra) != 0) return null;
    var count: usize = 0;
    if (mp.tensor_buft_overrides != null) {
        while (count < fit_overrides.len and fit_overrides[count].pattern != null) count += 1;
    }
    return .{
        .ctx = n_ctx,
        .ngl = if (mp.n_gpu_layers < 0) 999 else mp.n_gpu_layers,
        .overrides = if (count > 0) fit_overrides.ptr else null,
        .n_overrides = count,
    };
}

/// The plan from the metadata alone (`estimate`), when llama.cpp can't
/// measure: every layer at the first batches that fit, else the share of
/// the layers that fits with the small ones.
fn planEstimated(opts: Options, free: u64, room: u64) Plan {
    const meta = modelMeta(opts);
    for (batch_ladder) |b| {
        const est = estimate(meta, opts.ctx, b);
        if (est.total() <= room) return .{ .ctx = opts.ctx, .batches = b, .ngl = 999, .layers = meta.layers, .experts = meta.experts, .free = free };
    }
    const est = estimate(meta, opts.ctx, Batches.small);
    const reserve = est.kv + est.compute;
    const share = if (room > reserve and est.weights > 0) @as(f64, @floatFromInt(room - reserve)) / @as(f64, @floatFromInt(est.weights)) else 0;
    const ngl: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(meta.layers)) * @min(share, 1)));
    return .{ .ctx = opts.ctx, .ngl = ngl, .layers = meta.layers, .experts = meta.experts, .free = free };
}

/// The size of the file at `path` (0: none, or unreadable).
pub fn fileBytes(path: ?[:0]const u8) u64 {
    const p = path orelse return 0;
    return (std.Io.Dir.cwd().statFile(protocol.io, p, .{}) catch return 0).size;
}

/// The first `n` blocks' expert-tensor patterns as CPU-buffer overrides
/// (NUL-terminated: llama.cpp reads them as C strings); their count. At
/// most as many as `patterns` holds: a model with more blocks keeps the
/// later blocks' experts on the GPU.
/// The order blocks' experts go to system RAM in (`writeMoeOverrides`):
/// block order, unless a plan chose one (`planLooped`) for its first
/// `moe_blocks` entries.
var moe_order: [128]u8 = blk: {
    var o: [128]u8 = undefined;
    for (&o, 0..) |*x, i| x.* = @intCast(i);
    break :blk o;
};
var moe_blocks: usize = 0;

pub fn writeMoeOverrides(patterns: *[128][96]u8, overrides: *[129]c.llama_model_tensor_buft_override, n: usize) usize {
    var written: usize = 0;
    for (0..@min(n, patterns.len)) |i| {
        const bi: usize = if (i < moe_blocks) moe_order[i] else i;
        const p = std.fmt.bufPrint(&patterns[written], "blk\\.{d}{s}", .{ bi, ffn_exps_regex }) catch continue;
        patterns[written][p.len] = 0;
        overrides[written] = .{ .pattern = &patterns[written], .buft = c.ggml_backend_cpu_buffer_type() };
        written += 1;
    }
    overrides[written] = .{ .pattern = null, .buft = null };
    return written;
}

/// The context's parameters (also `measure`'s, so it measures what
/// loads).
pub fn contextParams(opts: Options, n_ctx: u32, batches: Batches, threads: i32) c.llama_context_params {
    var cparams = c.llama_context_default_params();
    cparams.n_ctx = n_ctx;
    // The prompt batches (chosen with the plan): they size the
    // logits and compute buffers, not the generation speed.
    cparams.n_batch = batches.batch;
    cparams.n_ubatch = batches.ubatch;
    cparams.n_threads = threads;
    cparams.n_threads_batch = threads;
    cparams.no_perf = true;
    cparams.abort_callback = abortCallback;
    cparams.type_k = opts.kv_type;
    cparams.type_v = opts.kv_type;
    cparams.flash_attn_type = opts.flash_attn;
    cparams.op_offload = opts.op_offload;
    // Sliding-window layers (Gemma) cache only their window, not the
    // whole context: llama.cpp's default sizes them for every token,
    // 22 GB for Gemma 4 12B at 128k, so the context never fit. The
    // prompt cache checks the window before reusing a prefix
    // (`evalText`).
    cparams.swa_full = false;
    return cparams;
}

fn abortCallback(_: ?*anyopaque) callconv(.c) bool {
    return protocol.cancel.load(.acquire);
}
