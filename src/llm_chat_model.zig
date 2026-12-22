//! Loading and ownership of the chat model, context, and vision projector.
const std = @import("std");
const oriel = @import("oriel");
const c = oriel.llama.c;
const chat_format = @import("chat_format.zig");
const fit = @import("llm_fit.zig");
const protocol = @import("llm_protocol.zig");

/// The chat model with its context and (optional) vision projector.
pub const ChatModel = struct {
    model: *c.llama_model,
    ctx: *c.llama_context,
    threadpool: c.ggml_threadpool_t,
    vision: ?*c.mtmd_context,
    ngl: i32,
    /// The prompt micro-batch the plan chose (the prefill loop feeds
    /// llama_decode this many tokens at a time).
    n_ubatch: u32,
    template: ?[]const u8,
    format: chat_format.Format,

    /// Null (the reason on stderr) when it can't be loaded.
    pub fn load(opts: fit.Options, gpus: usize, threads: i32) ?ChatModel {
        const extra = fit.fileBytes(opts.mmproj) + fit.fileBytes(opts.embed_model);
        const plan = fit.planLoad(opts, gpus, extra);
        logPlan(opts, plan);

        var placement: Placement = .{
            .plan = plan,
            .ngl = plan.ngl,
            .overrides = plan.overrides,
            .n_overrides = plan.n_overrides,
            .blocks = if (plan.blocks > 0) plan.blocks else @intCast(@max(plan.layers, 0)),
        };
        placement.applyMoeSetting(opts, gpus);
        const loaded = loadWithRetry(opts, gpus, threads, extra, &placement) orelse return null;
        const model = loaded.model;
        const ctx = loaded.ctx;
        const ngl = placement.ngl;

        // A resident threadpool (what llama-server does): without one, ggml
        // builds a disposable pool — spawns and joins all the threads — for
        // every graph compute, and in split mode (experts in system RAM)
        // there is one per CPU/GPU boundary, dozens per generated token.
        // From the CPU backend llama.cpp computes on: Oriel may register an
        // x86-64-v3 build of it, and a pool made by the executable's own
        // (baseline) copy would run its kernels on every worker thread.
        var tpp = c.ggml_threadpool_params_default(threads);
        const tp = if (cpuProc(ThreadpoolNew, "ggml_threadpool_new")) |new| new(&tpp) else c.ggml_threadpool_new(&tpp);
        c.llama_attach_threadpool(ctx, tp, tp);

        const vision: ?*c.mtmd_context = if (opts.mmproj) |path| loadVision(path, model, ngl > 0, threads) else null;

        const template: ?[]const u8 = if (c.llama_model_chat_template(model, null)) |t| std.mem.span(t) else null;
        return .{ .model = model, .ctx = ctx, .threadpool = tp, .vision = vision, .ngl = ngl, .n_ubatch = placement.plan.batches.ubatch, .template = template, .format = chat_format.detect(template) };
    }

    /// The plan, on stderr (the app's log).
    const Loaded = struct { model: *c.llama_model, ctx: *c.llama_context };
    const LoadResult = union(enum) { loaded: Loaded, weights_failed, context_failed };

    fn loadWithRetry(opts: fit.Options, gpus: usize, threads: i32, extra: u64, placement: *Placement) ?Loaded {
        var attempts: usize = 0;
        while (true) {
            attempts += 1;
            switch (tryLoad(opts, threads, placement)) {
                .loaded => |loaded| return loaded,
                .context_failed => {
                    if (placement.n_overrides == 0 or !placement.canMoveExperts()) return null;
                    placement.moveExperts("no GPU memory left for the context");
                },
                .weights_failed => {
                    if (placement.ngl == 0) {
                        std.debug.print("ghostpen-llm: could not load the model {s} (unsupported or damaged file)\n", .{opts.model});
                        return null;
                    }
                    // The previous runner's GPU memory may still be freeing.
                    if (attempts == 1 and gpus > 0 and placement.replan(opts, gpus, extra)) continue;
                    if (placement.canMoveExperts()) {
                        placement.moveExperts("not enough GPU memory");
                    } else {
                        placement.ngl = if (placement.ngl >= 999)
                            @max(@divTrunc(placement.plan.layers * 2, 3), 0)
                        else
                            @divTrunc(placement.ngl, 2);
                        std.debug.print("ghostpen-llm: not enough GPU memory, retrying with {d} layers on the GPU\n", .{placement.ngl});
                    }
                },
            }
        }
    }

    fn tryLoad(opts: fit.Options, threads: i32, placement: *const Placement) LoadResult {
        var params = c.llama_model_default_params();
        params.n_gpu_layers = placement.ngl;
        if (placement.n_overrides > 0) {
            // Read expert weights into RAM to avoid refaulting clean mmap pages.
            params.load_mode = c.LLAMA_LOAD_MODE_NONE;
            params.tensor_buft_overrides = placement.overrides;
        }
        const model = c.llama_model_load_from_file(opts.model.ptr, params) orelse return .weights_failed;
        var planned = opts;
        planned.ctx = placement.plan.ctx;
        planned.op_offload = placement.plan.op_offload;
        const ctx = createContext(model, planned, placement.plan.batches, threads) orelse {
            c.llama_model_free(model);
            return .context_failed;
        };
        return .{ .loaded = .{ .model = model, .ctx = ctx } };
    }

    const Placement = struct {
        plan: fit.Plan,
        ngl: i32,
        overrides: @FieldType(fit.Plan, "overrides"),
        n_overrides: usize,
        blocks: usize,
        // llama.cpp borrows these until loading finishes.
        patterns: [128][96]u8 = undefined,
        override_buf: [129]c.llama_model_tensor_buft_override = undefined,

        fn setOverrides(self: *Placement, n: usize) void {
            self.n_overrides = fit.writeMoeOverrides(&self.patterns, &self.override_buf, n);
            self.overrides = &self.override_buf;
        }

        fn applyMoeSetting(self: *Placement, opts: fit.Options, gpus: usize) void {
            if (gpus == 0 or self.plan.experts == 0 or opts.moe_pct == 0) return;
            const n = @min(@max(self.blocks * @as(usize, opts.moe_pct) / 100 + 1, 1), self.blocks);
            if (n <= self.n_overrides) return;
            self.setOverrides(n);
            self.ngl = 999;
            std.debug.print("ghostpen-llm: MoE experts of {d} of {d} blocks in system RAM (Settings)\n", .{ self.n_overrides, self.blocks });
        }

        fn replan(self: *Placement, opts: fit.Options, gpus: usize, extra: u64) bool {
            std.debug.print("ghostpen-llm: load failed; the previous runner's GPU memory may still be freeing — retrying\n", .{});
            std.Io.sleep(protocol.io, .fromSeconds(2), .awake) catch {};
            const fresh = fit.planLoad(opts, gpus, extra);
            if (fresh.ngl == self.ngl and fresh.n_overrides == self.n_overrides and fresh.ctx == self.plan.ctx) return false;
            self.plan = fresh;
            logPlan(opts, fresh);
            self.ngl = fresh.ngl;
            self.overrides = fresh.overrides;
            self.n_overrides = fresh.n_overrides;
            return true;
        }

        fn canMoveExperts(self: *const Placement) bool {
            return self.plan.experts != 0 and self.ngl >= 999 and self.n_overrides < @min(self.blocks, self.patterns.len);
        }

        fn moveExperts(self: *Placement, why: []const u8) void {
            const more = @min(self.n_overrides + @max(self.blocks / 8, 1), self.blocks);
            std.debug.print("ghostpen-llm: {s}: {d} of {d} blocks' experts in system RAM\n", .{ why, more, self.blocks });
            self.setOverrides(more);
        }
    };

    fn logPlan(opts: fit.Options, plan: fit.Plan) void {
        if (plan.free == 0) return;
        const free_mib = plan.free >> 20;
        if (plan.ngl >= 999 and plan.n_overrides == 0) {
            if (plan.need > 0) {
                std.debug.print("ghostpen-llm: {d} of {d} MiB of free GPU memory: every layer on the GPU, a {d}-token context, prompt batches {d}/{d}\n", .{ plan.need >> 20, free_mib, plan.ctx, plan.batches.batch, plan.batches.ubatch });
            } else {
                std.debug.print("ghostpen-llm: {d} MiB of free GPU memory: every layer on the GPU (estimated), prompt batches {d}/{d}\n", .{ free_mib, plan.batches.batch, plan.batches.ubatch });
            }
            if (plan.ctx < opts.ctx) std.debug.print("ghostpen-llm: the context is {d} tokens instead of {d} so the whole model fits on the GPU\n", .{ plan.ctx, opts.ctx });
        } else {
            const layers = if (plan.ngl >= 999) plan.layers else plan.ngl;
            std.debug.print("ghostpen-llm: the model doesn't fit the {d} MiB of free GPU memory: {d} of {d} layers on the GPU, {d} tensor groups in system RAM, a {d}-token context\n", .{ free_mib, layers, plan.layers, plan.n_overrides, plan.ctx });
        }
    }

    /// The vision projector: on the GPU with the model; without it (null,
    /// the reason on stderr) the model still answers text.
    fn loadVision(path: [:0]const u8, model: *c.llama_model, gpu: bool, threads: i32) ?*c.mtmd_context {
        var mp = c.mtmd_context_params_default();
        mp.use_gpu = gpu;
        mp.n_threads = threads;
        mp.print_timings = false;
        mp.warmup = false;
        const m = c.mtmd_init_from_file(path.ptr, model, mp) orelse {
            std.debug.print("ghostpen-llm: could not load the vision projector {s}; images won't be read\n", .{path});
            return null;
        };
        if (!c.mtmd_support_vision(m)) {
            c.mtmd_free(m);
            std.debug.print("ghostpen-llm: {s} has no vision encoder; images won't be read\n", .{path});
            return null;
        }
        return m;
    }

    /// The context: as asked, capped at what the model was trained for; on
    /// failure (out of memory) halved down to 2048. Null (the reason on
    /// stderr) when even that fails.
    fn createContext(model: *c.llama_model, opts: fit.Options, batches: fit.Batches, threads: i32) ?*c.llama_context {
        const trained: u32 = @intCast(@max(c.llama_model_n_ctx_train(model), 512));
        var n_ctx = @max(@min(opts.ctx, trained), 512);
        while (true) {
            if (c.llama_init_from_model(model, fit.contextParams(opts, n_ctx, batches, threads))) |ctx| return ctx;
            if (n_ctx <= 2048) {
                std.debug.print("ghostpen-llm: could not create a {d}-token context (out of memory?)\n", .{n_ctx});
                return null;
            }
            n_ctx = @max(n_ctx / 2, 2048);
            std.debug.print("ghostpen-llm: retrying with a {d}-token context\n", .{n_ctx});
        }
    }

    pub fn deinit(self: *ChatModel) void {
        if (self.vision) |m| c.mtmd_free(m);
        c.llama_free(self.ctx);
        if (self.threadpool) |tp| {
            if (cpuProc(ThreadpoolFree, "ggml_threadpool_free")) |free| free(tp) else c.ggml_threadpool_free(tp);
        }
        c.llama_model_free(self.model);
    }
};

const ThreadpoolNew = *const fn (*c.struct_ggml_threadpool_params) callconv(.c) c.ggml_threadpool_t;
const ThreadpoolFree = *const fn (c.ggml_threadpool_t) callconv(.c) void;

/// A function of the registered CPU backend by name (its
/// `get_proc_address`), or null.
fn cpuProc(comptime T: type, name: [*:0]const u8) ?T {
    const dev = c.ggml_backend_dev_by_type(c.GGML_BACKEND_DEVICE_TYPE_CPU) orelse return null;
    const reg = c.ggml_backend_dev_backend_reg(dev) orelse return null;
    const f = c.ggml_backend_reg_get_proc_address(reg, name) orelse return null;
    // Function pointers are 4-aligned on aarch64 (macOS); `*anyopaque` is 1.
    return @ptrCast(@alignCast(f));
}
