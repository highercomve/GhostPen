//! Command-line setup and dispatch for the local model process.
const std = @import("std");
const oriel = @import("oriel");
const c = oriel.llama.c;
const fit = @import("llm_fit.zig");
const protocol = @import("llm_protocol.zig");
const ChatModel = @import("llm_chat_model.zig").ChatModel;
const Embedder = @import("llm_embedder.zig").Embedder;
const generation = @import("llm_engine.zig");
const Engine = generation.Engine;

fn parseKvType(s: []const u8) ?c.ggml_type {
    if (std.mem.eql(u8, s, "f16")) return c.GGML_TYPE_F16;
    if (std.mem.eql(u8, s, "q8_0")) return c.GGML_TYPE_Q8_0;
    if (std.mem.eql(u8, s, "q4_0")) return c.GGML_TYPE_Q4_0;
    return null;
}

fn parseFlashAttn(s: []const u8) ?c.llama_flash_attn_type {
    if (std.mem.eql(u8, s, "auto")) return c.LLAMA_FLASH_ATTN_TYPE_AUTO;
    if (std.mem.eql(u8, s, "on")) return c.LLAMA_FLASH_ATTN_TYPE_ENABLED;
    if (std.mem.eql(u8, s, "off")) return c.LLAMA_FLASH_ATTN_TYPE_DISABLED;
    return null;
}

fn logCallback(level: c.ggml_log_level, text: [*c]const u8, _: ?*anyopaque) callconv(.c) void {
    if (level != c.GGML_LOG_LEVEL_ERROR) return;
    std.debug.print("{s}", .{std.mem.span(text)});
}

pub fn main(process_io: std.Io, gpa: std.mem.Allocator, args: []const []const u8) u8 {
    protocol.init(process_io);
    const io = process_io;

    var args_arena: std.heap.ArenaAllocator = .init(gpa);
    defer args_arena.deinit();
    var options: RunnerOptions = .{};
    const status = options.parse(args_arena.allocator(), args);
    if (status != 0) return status;
    const opts = options.model;

    c.llama_log_set(logCallback, null);
    c.ggml_log_set(logCallback, null);
    c.mtmd_helper_log_set(logCallback, null);
    const start = std.Io.Clock.awake.now(io);
    const gpus: usize = if (opts.cpu) 0 else oriel.ggml_gpu.load(io);
    c.llama_backend_init();
    defer c.llama_backend_free();
    // Physical cores: generation is memory-bound, and the SMT siblings only
    // add contention (highllama's -t 8 on an 8-core/16-thread machine).
    const logical = std.Thread.getCpuCount() catch 4;
    const threads: i32 = @intCast(if (logical >= 16) logical / 2 else logical);
    if (options.measure) return fit.measure(opts, gpus, threads, options.contexts());
    return serve(io, gpa, opts, gpus, threads, start);
}

fn serve(io: std.Io, gpa: std.mem.Allocator, opts: fit.Options, gpus: usize, threads: i32, start: std.Io.Timestamp) u8 {

    // The chat model, unless this runner only embeds (`--embed-model` alone:
    // a search doesn't load a chat model).
    var chat: ?ChatModel = if (opts.model.len > 0) (ChatModel.load(opts, gpus, threads) orelse return 1) else null;
    defer if (chat) |*m| m.deinit();

    var embedder: ?Embedder = if (opts.embed_model) |path| Embedder.load(path, gpus > 0, threads) catch |err| blk: {
        std.debug.print("ghostpen-llm: could not load the embedding model {s} ({s}); no embeddings\n", .{ path, @errorName(err) });
        if (chat == null) return 1; // nothing else to serve
        break :blk null;
    } else null;
    defer if (embedder) |*e| e.deinit();

    announce(io, start, gpus, if (chat) |*m| m else null, if (embedder) |*e| e else null);

    var engine: ?Engine = if (chat) |m| blk: {
        const vocab = c.llama_model_get_vocab(m.model).?;
        var why: ?[]u8 = null;
        const templates = oriel.llama.ChatTemplates.init(gpa, m.model, null, &why) catch |err| t: {
            std.debug.print("ghostpen-llm: no chat template for requests ({s}: {s})\n", .{ @errorName(err), why orelse "" });
            break :t null;
        };
        if (why) |w| gpa.free(w);
        break :blk .{ .gpa = gpa, .model = m.model, .ctx = m.ctx, .vocab = vocab, .format = m.format, .template = m.template, .templates = templates, .vision = m.vision, .n_ubatch = m.n_ubatch, .specials = generation.controlTexts(gpa, vocab, m.vision != null) };
    } else null;

    defer if (engine) |*e| {
        e.cached.deinit(gpa);
        gpa.free(e.checkpoint_state);
        gpa.free(e.checkpoint_tokens);
        gpa.free(e.specials.texts);
        if (e.templates) |t| t.deinit();
    };

    return readRequests(io, gpa, if (engine) |*e| e else null, if (embedder) |*e| e else null);
}

fn announce(io: std.Io, start: std.Io.Timestamp, gpus: usize, chat: ?*const ChatModel, embedder: ?*const Embedder) void {
    const load_ms = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    protocol.send(.{
        .ready = true,
        .chat = chat != null,
        .ctx = if (chat) |m| c.llama_n_ctx(m.ctx) else 0,
        .gpu = if (gpus > 0) (oriel.ggml_gpu.gpuName() orelse "GPU") else null,
        .gpu_layers = if (chat) |m| m.ngl else 0,
        .format = if (chat) |m| @tagName(m.format) else "",
        .vision = if (chat) |m| m.vision != null else false,
        .embed_dim = if (embedder) |e| e.dim else 0,
        .load_ms = load_ms,
    });
}

fn readRequests(io: std.Io, gpa: std.mem.Allocator, engine: ?*Engine, embedder: ?*Embedder) u8 {
    // Requests: the worker generates; this thread keeps reading so a cancel
    // gets through.
    const in_buf = gpa.alloc(u8, protocol.max_line_bytes) catch return 1;
    defer gpa.free(in_buf);
    var reader = std.Io.File.stdin().readerStreaming(io, in_buf);
    var worker: ?std.Thread = null;
    defer if (worker) |t| {
        protocol.cancel.store(true, .release);
        t.join();
    };
    while (true) {
        const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                // Skip the rest of that line (the reader keeps it otherwise).
                _ = reader.interface.discardDelimiterInclusive('\n') catch break;
                protocol.sendError(0, "The text is too long for the built-in model.");
                continue;
            },
            else => break,
        } orelse break;
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        // Copies of the strings: `line` points into the stdin buffer, which
        // this thread keeps refilling while the worker uses the request.
        const parsed = std.json.parseFromSlice(protocol.Request, gpa, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
            protocol.sendError(0, "Malformed request.");
            continue;
        };
        dispatch(gpa, engine, embedder, &worker, parsed);
    }
    return 0;
}

fn dispatch(gpa: std.mem.Allocator, engine: ?*Engine, embedder: ?*Embedder, worker: *?std.Thread, parsed: std.json.Parsed(protocol.Request)) void {
    const req = parsed.value;
    if (std.mem.eql(u8, req.cmd, "cancel")) {
        parsed.deinit();
        protocol.cancel.store(true, .release);
        return;
    }
    if (std.mem.eql(u8, req.cmd, "embed")) {
        // The embedding model has its own context and can run alongside chat.
        defer parsed.deinit();
        const e = embedder orelse return protocol.sendError(req.id, "No embedding model is loaded.");
        e.embedTexts(gpa, req.id, req.texts, req.reject_overflow);
        return;
    }
    if (!std.mem.eql(u8, req.cmd, "chat")) {
        protocol.sendError(req.id, "Unknown command.");
        parsed.deinit();
        return;
    }
    scheduleChat(engine, worker, parsed);
}

fn scheduleChat(engine: ?*Engine, worker: *?std.Thread, parsed: std.json.Parsed(protocol.Request)) void {
    const req = parsed.value;
    const eng = engine orelse {
        protocol.sendError(req.id, "This runner has no chat model (embeddings only).");
        parsed.deinit();
        return;
    };
    if (protocol.busy.load(.acquire)) {
        protocol.sendError(req.id, "The built-in model is busy.");
        parsed.deinit();
        return;
    }
    if (worker.*) |t| t.join();
    worker.* = null;
    protocol.cancel.store(false, .release);
    protocol.busy.store(true, .release);
    worker.* = std.Thread.spawn(.{}, Engine.run, .{ eng, parsed }) catch {
        protocol.busy.store(false, .release);
        protocol.sendError(req.id, "Could not start the request.");
        parsed.deinit();
        return;
    };
}

const Flag = enum { cpu, measure, model, plans, mmproj, ctx, embed_model, kv_type, flash_attn, moe_pct, min_ctx, measure_ctx };
const flags = std.StaticStringMap(Flag).initComptime(.{
    .{ "--cpu", .cpu },
    .{ "--measure", .measure },
    .{ "--model", .model },
    .{ "--plans", .plans },
    .{ "--mmproj", .mmproj },
    .{ "--ctx", .ctx },
    .{ "--embed-model", .embed_model },
    .{ "--kv-type", .kv_type },
    .{ "--flash-attn", .flash_attn },
    .{ "--moe-pct", .moe_pct },
    .{ "--min-ctx", .min_ctx },
    .{ "--measure-ctx", .measure_ctx },
});

const RunnerOptions = struct {
    model: fit.Options = .{ .model = "" },
    measure: bool = false,
    context_buf: [16]u32 = undefined,
    context_len: usize = 0,

    fn contexts(self: *const RunnerOptions) []const u32 {
        return if (self.context_len == 0) &fit.default_measure_ctxs else self.context_buf[0..self.context_len];
    }

    fn parse(self: *RunnerOptions, arena: std.mem.Allocator, args: []const []const u8) u8 {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const flag = flags.get(args[i]) orelse continue;
            switch (flag) {
                .cpu => self.model.cpu = true,
                .measure => self.measure = true,
                else => {
                    if (i + 1 >= args.len) continue;
                    i += 1;
                    self.apply(arena, flag, args[i]) catch |err| return if (err == error.OutOfMemory) 1 else 2;
                },
            }
        }
        if (self.model.model.len > 0 or self.model.embed_model != null) return 0;
        std.debug.print("ghostpen-llm: nothing to load: --model and/or --embed-model\n", .{});
        return 2;
    }

    fn apply(self: *RunnerOptions, arena: std.mem.Allocator, flag: Flag, value: []const u8) !void {
        switch (flag) {
            .plans => {}, // accepted for older clients
            .model => self.model.model = try arena.dupeZ(u8, value),
            .mmproj => self.model.mmproj = try arena.dupeZ(u8, value),
            .embed_model => self.model.embed_model = try arena.dupeZ(u8, value),
            .ctx => self.model.ctx = std.fmt.parseInt(u32, value, 10) catch 8192,
            .min_ctx => self.model.min_ctx = std.fmt.parseInt(u32, value, 10) catch 0,
            .kv_type => self.model.kv_type = parseKvType(value) orelse {
                std.debug.print("ghostpen-llm: --kv-type must be f16, q8_0 or q4_0 (got {s})\n", .{value});
                return error.InvalidOption;
            },
            .flash_attn => self.model.flash_attn = parseFlashAttn(value) orelse {
                std.debug.print("ghostpen-llm: --flash-attn must be auto, on or off (got {s})\n", .{value});
                return error.InvalidOption;
            },
            .moe_pct => {
                const pct = std.fmt.parseInt(u8, value, 10) catch 0;
                if (pct > 100) {
                    std.debug.print("ghostpen-llm: --moe-pct must be 0-100 (got {s})\n", .{value});
                    return error.InvalidOption;
                }
                self.model.moe_pct = pct;
            },
            .measure_ctx => {
                self.context_len = fit.parseInts(value, &self.context_buf).len;
                if (self.context_len == 0) {
                    std.debug.print("ghostpen-llm: --measure-ctx takes contexts like 65536,131072 (got {s})\n", .{value});
                    return error.InvalidOption;
                }
            },
            .cpu, .measure => unreachable,
        }
    }
};

test "runner options accept legacy plans and honor later settings" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    var options: RunnerOptions = .{};
    try std.testing.expectEqual(@as(u8, 0), options.parse(scratch.allocator(), &.{
        "--model", "first.gguf", "--plans", "old.json", "--model", "second.gguf", "--cpu", "--measure-ctx", "1024,2048",
    }));
    try std.testing.expectEqualStrings("second.gguf", options.model.model);
    try std.testing.expect(options.model.cpu);
    try std.testing.expectEqualSlices(u32, &.{ 1024, 2048 }, options.contexts());
}
