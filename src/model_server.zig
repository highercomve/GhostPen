//! The model service: GhostPen's built-in models for other local apps
//! (GhostReel first), on the transcription server's port, so two apps don't
//! each load a model into GPU memory. It uses the very runners GhostPen's
//! own features use (`local_llm.zig`, `models.zig`), so a request from
//! another app never loads a second copy.
//!
//! The OpenAI-compatible routes, shaped like llama-server's where clients
//! probe them (GhostReel's `probe.rs`):
//!
//! - `POST /v1/chat/completions`: messages (text, and `image_url` data URLs
//!   when the model has a vision projector), `max_tokens`, `temperature`,
//!   `stream`, `top_p`, `top_k`, `min_p`, `presence_penalty`,
//!   `frequency_penalty`, `repeat_penalty` (unset: Settings → Built-in
//!   models → Runner, `Defaults`), thinking, and `response_format` `json_schema` (the answer
//!   matches the schema). Thinking is on unless the request turns it off
//!   (`reasoning_effort: "none"`, `chat_template_kwargs.enable_thinking` or
//!   `think` false); the reasoning comes back as `reasoning_content`.
//!   GhostPen's own features don't go through here and keep theirs off.
//!   The runner takes one system and one user turn: earlier turns are folded
//!   into the user text. An agent that keeps making the same tool call and
//!   getting the same result is told so after the second time and gets no
//!   tools after the third (`repeatedTurns`), so it answers instead of looping.
//!   The `model` field selects any installed built-in model; an omitted model
//!   uses the configured default. The runner loads on demand and switches models.
//! - `POST /v1/embeddings`: `input` (a string or strings), 768-dim vectors
//!   from embeddinggemma when it's on disk (GhostReel's or LM Studio's copy).
//!   Beside OpenAI's fields, each item has `tokens` and `truncated` and the
//!   list has `n_ctx` and `digest` (the model file's SHA-256). An input
//!   longer than `n_ctx` tokens is embedded from its start; with
//!   `"reject_overflow":true` it is a 400 (`context_length_exceeded`).
//! - `GET /v1/models`: all installed chat models (configured model first),
//!   plus transcription and embeddings. Chat models load on first request.
//! - `GET /props`: `modalities.vision` and `total_slots` (1); `GET /slots`:
//!   the context size.
//! - `GET /metrics`: the built-in model's performance counters (src/metrics.zig):
//!   requests, tokens and wall-clock of prompt and generation, tokens/s of
//!   the totals, the last request and the one running now.
//! - `POST /unload` (`{"models":["chat","embeddings","stt"]}`, or no body
//!   for all): stop those runners now, freeing their (GPU) memory, e.g. when
//!   a job is over.
//!
//! Models load when a request needs them (chat, embeddings and whisper each
//! in its own runner) and stop after a while unused. A request's
//! `keep_alive` (Ollama's: seconds, or "30s", "5m", "1h"; 0 = unload right
//! after the answer; negative = the default) sets how long its runner stays.
//!
//! Other apps find it through a discovery file (`discoveryPath`), written
//! when the server listens: its URL, this process's pid and what it serves.

const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const services = @import("app_services.zig");
const ai = @import("ai.zig");
const local_llm = @import("local_llm.zig");
const ai_stream = @import("ai_stream.zig");
const metrics = @import("metrics.zig");
const models = @import("models.zig");
const llm_models = @import("llm_models.zig");
const settings = @import("settings.zig");

const parsed_chat = @import("model_chat_request.zig");
const ChatRequest = parsed_chat.ChatRequest;
const ToolAnswer = parsed_chat.ToolAnswer;
const keepAliveMs = parsed_chat.keepAliveMs;
const parseChat = parsed_chat.parseChat;

const log = std.log.scoped(.model_server);
const gpa = std.heap.smp_allocator;

pub const Reply = struct { status: std.http.Status = .ok, body: []const u8, content_type: []const u8 = "application/json" };

pub fn errorReply(status: std.http.Status, message: []const u8, arena: std.mem.Allocator) Reply {
    const body = std.json.Stringify.valueAlloc(arena, .{ .@"error" = .{ .message = message, .type = "invalid_request_error" } }, .{}) catch "{}";
    return .{ .status = status, .body = body };
}

/// The built-in model's runner configuration, or null (logged) when it
/// isn't downloaded.
fn config(arena: std.mem.Allocator, selected: ?[]const u8, why: *[]const u8) ?local_llm.Config {
    var diag: ai.Diag = .{};
    return (if (selected) |model| services.context.?.builtinConfigForModel(arena, model, &diag) else services.context.?.builtinConfig(arena, &diag)) catch {
        why.* = if (diag.message.len > 0) diag.message else "the built-in model isn't available";
        return null;
    };
}

fn modelName(cfg: local_llm.Config) []const u8 {
    const base = std.fs.path.basename(cfg.model);
    return if (std.ascii.endsWithIgnoreCase(base, ".gguf")) base[0 .. base.len - ".gguf".len] else base;
}

fn embedName(cfg: local_llm.Config) ?[]const u8 {
    const p = cfg.embed_model orelse return null;
    const base = std.fs.path.basename(p);
    return if (std.ascii.endsWithIgnoreCase(base, ".gguf")) base[0 .. base.len - ".gguf".len] else base;
}

/// The chat and embedding entries for `/v1/models` (after the whisper one).
pub fn modelEntries(arena: std.mem.Allocator) ![]const ModelEntry {
    const dirs = try services.context.?.llmDirs(arena);
    const status = try llm_models.status(services.io(), arena, dirs);
    var why: []const u8 = "";
    const cfg = config(arena, null, &why);
    var list: std.ArrayList(ModelEntry) = .empty;
    // The configured model comes first, so clients using the default alias
    // retain GhostPen's selected model.
    if (cfg) |active| {
        for (status.models) |m| if (m.path.len > 0 and std.mem.eql(u8, m.path, active.model)) {
            try list.append(arena, .{ .id = m.id, .capabilities = .{ .chat = true, .vision = m.vision } });
        };
        for (status.others) |m| if (std.mem.eql(u8, m.path, active.model)) {
            try list.append(arena, .{ .id = m.id, .capabilities = .{ .chat = true, .vision = m.vision } });
        };
    }
    for (status.models) |m| {
        if (m.path.len == 0 or (cfg != null and std.mem.eql(u8, m.path, cfg.?.model))) continue;
        try list.append(arena, .{ .id = m.id, .capabilities = .{ .chat = true, .vision = m.vision } });
    }
    for (status.others) |m| {
        if (cfg != null and std.mem.eql(u8, m.path, cfg.?.model)) continue;
        try list.append(arena, .{ .id = m.id, .capabilities = .{ .chat = true, .vision = m.vision } });
    }
    if (cfg) |active| if (embedName(active)) |e| try list.append(arena, .{ .id = e, .capabilities = .{ .embeddings = true } });
    return list.items;
}

pub const ModelEntry = struct {
    id: []const u8,
    object: []const u8 = "model",
    owned_by: []const u8 = "ghostpen",
    capabilities: struct { chat: bool = false, vision: bool = false, embeddings: bool = false },
};

pub fn propsReply(arena: std.mem.Allocator) !Reply {
    var why: []const u8 = "";
    const cfg = config(arena, null, &why) orelse return errorReply(.service_unavailable, why, arena);
    return .{ .body = try std.json.Stringify.valueAlloc(arena, .{
        .model_path = cfg.model,
        .total_slots = 1,
        .modalities = .{ .vision = cfg.mmproj != null, .audio = false },
        .default_generation_settings = .{ .n_ctx = cfg.ctx },
    }, .{}) };
}

pub fn slotsReply(arena: std.mem.Allocator) !Reply {
    var why: []const u8 = "";
    const cfg = config(arena, null, &why) orelse return errorReply(.service_unavailable, why, arena);
    return .{ .body = try std.json.Stringify.valueAlloc(arena, .{.{ .id = 0, .n_ctx = cfg.ctx }}, .{}) };
}

/// `GET /metrics`: the built-in model's counters (src/metrics.zig), what it
/// runs on, and the speed of the last request and the one running now.
pub fn metricsReply(io: std.Io, arena: std.mem.Allocator) !Reply {
    var why: []const u8 = "";
    const cfg = config(arena, null, &why);
    return .{ .body = try metricsBody(arena, metrics.snapshot(io, arena), cfg) };
}

fn metricsBody(arena: std.mem.Allocator, snap: metrics.Snapshot, cfg: ?local_llm.Config) ![]const u8 {
    const info: ?metrics.Info = snap.loaded;
    return std.json.Stringify.valueAlloc(arena, .{
        // The loaded model, else what a request would use.
        .model = if (info) |i| i.model else if (cfg) |c| std.fs.path.basename(c.model) else "",
        .loaded = local_llm.loaded(),
        .gpu = if (info) |i| i.gpu else "",
        .ctx = if (info) |i| i.ctx else if (cfg) |c| c.ctx else 0,
        .load_ms = if (info) |i| i.load_ms else 0,
        .requests = snap.requests,
        .failed_requests = snap.failed_requests,
        .prompt_tokens = snap.prompt_tokens,
        .prompt_ms = snap.prompt_ms,
        .prompt_tokens_second = perSecond(snap.prompt_tokens, snap.prompt_ms),
        .gen_tokens = snap.gen_tokens,
        .gen_ms = snap.gen_ms,
        .gen_tokens_second = perSecond(snap.gen_tokens, snap.gen_ms),
        .last = if (snap.last) |l| .{
            .prompt_tokens = l.usage.prompt_tokens,
            .prompt_ms = l.usage.prompt_ms,
            .prompt_tokens_second = perSecond(l.usage.prompt_tokens, l.usage.prompt_ms),
            .gen_tokens = l.usage.gen_tokens,
            .gen_ms = l.usage.gen_ms,
            .gen_tokens_second = perSecond(l.usage.gen_tokens, l.usage.gen_ms),
            .finished = l.finished,
        } else null,
        .in_flight = if (snap.in_flight) |f| .{
            .model = f.info.model,
            .gpu = f.info.gpu,
            .ctx = f.info.ctx,
            .elapsed_ms = f.usage.prompt_ms + f.usage.gen_ms,
            .prompt_tokens = f.usage.prompt_tokens,
            .prompt_ms = f.usage.prompt_ms,
            .prompt_tokens_second = perSecond(f.usage.prompt_tokens, f.usage.prompt_ms),
            .gen_tokens = f.usage.gen_tokens,
            .gen_ms = f.usage.gen_ms,
            .gen_tokens_second = perSecond(f.usage.gen_tokens, f.usage.gen_ms),
        } else null,
    }, .{ .emit_null_optional_fields = false });
}

// ---- /unload --------------------------------------------------------------------------

pub fn unloadReply(io: std.Io, arena: std.mem.Allocator, body: []const u8) !Reply {
    var chat = true;
    var embeddings = true;
    var stt = true;
    if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return errorReply(.bad_request, "the body isn't JSON", arena);
        if (root == .object) if (root.object.get("models")) |m| if (m == .array) {
            chat = false;
            embeddings = false;
            stt = false;
            for (m.array.items) |item| if (item == .string) {
                if (std.mem.eql(u8, item.string, "chat")) chat = true;
                if (std.mem.eql(u8, item.string, "embeddings")) embeddings = true;
                if (std.mem.eql(u8, item.string, "stt")) stt = true;
            };
        };
    }
    if (chat) local_llm.unloadChat(io);
    if (embeddings) local_llm.unloadEmbeddings(io);
    if (stt) models.unload(io);
    log.info("unloaded on request:{s}{s}{s}", .{ if (chat) " chat" else "", if (embeddings) " embeddings" else "", if (stt) " stt" else "" });
    return .{ .body = try std.json.Stringify.valueAlloc(arena, .{ .unloaded = .{ .chat = chat, .embeddings = embeddings, .stt = stt } }, .{}) };
}

// ---- /v1/embeddings -----------------------------------------------------------------

/// Texts and bytes one embeddings request may carry: the runner embeds them
/// one by one, holding the embedding model the whole time.
const max_embed_inputs = 256;
const max_embed_bytes = 4 * 1024 * 1024;

pub fn embeddingsReply(io: std.Io, arena: std.mem.Allocator, body: []const u8) !Reply {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return errorReply(.bad_request, "the body isn't JSON", arena);
    const obj = switch (parsed) {
        .object => |o| o,
        else => return errorReply(.bad_request, "expected a JSON object", arena),
    };
    const input = obj.get("input") orelse return errorReply(.bad_request, "missing input", arena);
    var texts: std.ArrayList([]const u8) = .empty;
    switch (input) {
        .string => |t| try texts.append(arena, t),
        .array => |a| for (a.items) |item| switch (item) {
            .string => |t| try texts.append(arena, t),
            else => return errorReply(.bad_request, "input must be strings", arena),
        },
        else => return errorReply(.bad_request, "input must be a string or strings", arena),
    }
    if (texts.items.len == 0) return errorReply(.bad_request, "input is empty", arena);
    if (texts.items.len > max_embed_inputs) return errorReply(.bad_request, std.fmt.comptimePrint("too many inputs ({d} at most)", .{max_embed_inputs}), arena);
    var total: usize = 0;
    for (texts.items) |t| total += t.len;
    if (total > max_embed_bytes) return errorReply(.payload_too_large, "the inputs are too large (4 MB at most)", arena);

    var why: []const u8 = "";
    const cfg = config(arena, null, &why) orelse return errorReply(.service_unavailable, why, arena);
    if (cfg.embed_model == null) return errorReply(.service_unavailable, "no embedding model (embeddinggemma-300M-Q8_0.gguf) found in the model folders", arena);
    // Not OpenAI's: a caller that must never index half a text (Research)
    // asks for a too-long input to be refused instead of cut.
    const reject_overflow = switch (obj.get("reject_overflow") orelse .null) {
        .bool => |b| b,
        .null => false,
        else => return errorReply(.bad_request, "reject_overflow must be true or false", arena),
    };
    var info: local_llm.EmbedInfo = .{};
    var diag: []const u8 = "";
    const vectors = local_llm.embed(io, gpa, arena, cfg, .{ .texts = texts.items, .reject_overflow = reject_overflow, .info = &info, .keep_alive_ms = keepAliveMs(obj), .diag = &diag }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.LocalFailed => return if (info.overflow) |o| overflowReply(arena, o) else errorReply(.internal_server_error, diag, arena),
    };
    return .{ .body = try embeddingsBody(arena, vectors, info) };
}

/// The OpenAI embeddings list, plus what Research pins an index to: each
/// item's `tokens` and `truncated`, and the model's `n_ctx` and `digest`.
/// An older runner reports none of them: the counts are 0, the digest "".
pub fn embeddingsBody(arena: std.mem.Allocator, vectors: []const []const f32, info: local_llm.EmbedInfo) ![]const u8 {
    const Item = struct { object: []const u8 = "embedding", index: usize, embedding: []const f32, tokens: usize, truncated: bool };
    const data = try arena.alloc(Item, vectors.len);
    var total: usize = 0;
    for (data, vectors, 0..) |*d, v, i| {
        const tokens = if (i < info.tokens.len) info.tokens[i] else 0;
        d.* = .{ .index = i, .embedding = v, .tokens = tokens, .truncated = i < info.truncated.len and info.truncated[i] };
        total += tokens;
    }
    return std.json.Stringify.valueAlloc(arena, .{
        .object = "list",
        .model = info.model,
        .data = data,
        .usage = .{ .prompt_tokens = total, .total_tokens = total },
        .n_ctx = info.n_ctx,
        .digest = info.digest,
    }, .{});
}

/// 400 for an input longer than the embedding model reads (only with
/// `reject_overflow`): OpenAI's error shape and code, plus which input.
pub fn overflowReply(arena: std.mem.Allocator, o: local_llm.EmbedInfo.Overflow) Reply {
    const message = std.fmt.allocPrint(arena, "input {d} is too long: {d} tokens, the embedding model reads {d}", .{ o.index, o.tokens, o.n_ctx }) catch "an input is too long";
    const body = std.json.Stringify.valueAlloc(arena, .{ .@"error" = .{
        .message = message,
        .type = "invalid_request_error",
        .code = "context_length_exceeded",
        .index = o.index,
        .tokens = o.tokens,
        .n_ctx = o.n_ctx,
    } }, .{}) catch "{}";
    return .{ .status = .bad_request, .body = body };
}

test "embeddings: OpenAI's list with tokens, n_ctx and digest added; overflow is a 400 naming the input" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try embeddingsBody(arena, &.{ &.{ 0.6, 0.8 }, &.{ 1, 0 } }, .{ .model = "m", .tokens = &.{ 5, 7 }, .truncated = &.{ false, true }, .n_ctx = 2048, .digest = "sha256:ab" });
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    try std.testing.expectEqualStrings("list", v.object.get("object").?.string);
    const first = v.object.get("data").?.array.items[0].object;
    try std.testing.expectEqualStrings("embedding", first.get("object").?.string);
    try std.testing.expectEqual(@as(i64, 0), first.get("index").?.integer);
    try std.testing.expectEqual(@as(usize, 2), first.get("embedding").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 5), first.get("tokens").?.integer);
    try std.testing.expect(v.object.get("data").?.array.items[1].object.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 12), v.object.get("usage").?.object.get("prompt_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 2048), v.object.get("n_ctx").?.integer);
    try std.testing.expectEqualStrings("sha256:ab", v.object.get("digest").?.string);

    const refused = overflowReply(arena, .{ .index = 3, .tokens = 2311, .n_ctx = 2048 });
    try std.testing.expectEqual(std.http.Status.bad_request, refused.status);
    const e = (try std.json.parseFromSliceLeaky(std.json.Value, arena, refused.body, .{})).object.get("error").?.object;
    try std.testing.expectEqualStrings("context_length_exceeded", e.get("code").?.string);
    try std.testing.expectEqual(@as(i64, 3), e.get("index").?.integer);
}

fn completionId(buf: []u8) []const u8 {
    var r: [8]u8 = undefined;
    services.io().random(&r);
    return std.fmt.bufPrint(buf, "chatcmpl-{x}", .{std.mem.readInt(u64, &r, .little)}) catch "chatcmpl";
}

/// Tokens per second (the runner's wall-clock); 0 without a measurement.
fn perSecond(tokens: u64, ms: u64) f64 {
    if (tokens == 0 or ms == 0) return 0;
    return @as(f64, @floatFromInt(tokens)) * 1000.0 / @as(f64, @floatFromInt(ms));
}

/// OpenAI's `usage` and llama-server's `timings` from a finished request.
fn usageFields(res: local_llm.Result) struct {
    usage: struct { prompt_tokens: u64, completion_tokens: u64, total_tokens: u64 },
    timings: struct {
        prompt_n: u64,
        prompt_ms: u64,
        prompt_per_second: f64,
        predicted_n: u64,
        predicted_ms: u64,
        predicted_per_second: f64,
    },
} {
    const u: metrics.Usage = .{
        .prompt_tokens = res.prompt_tokens,
        .gen_tokens = res.gen_tokens,
        .prompt_ms = res.prompt_ms,
        .gen_ms = res.gen_ms,
    };
    return .{
        .usage = .{
            .prompt_tokens = u.prompt_tokens,
            .completion_tokens = u.gen_tokens,
            .total_tokens = u.prompt_tokens + u.gen_tokens,
        },
        .timings = .{
            .prompt_n = u.prompt_tokens,
            .prompt_ms = u.prompt_ms,
            .prompt_per_second = perSecond(u.prompt_tokens, u.prompt_ms),
            .predicted_n = u.gen_tokens,
            .predicted_ms = u.gen_ms,
            .predicted_per_second = perSecond(u.gen_tokens, u.gen_ms),
        },
    };
}

/// A non-streaming answer as a Reply; a streaming one written to `request`
/// (null returned: already answered).
pub fn chatReply(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request, body: []const u8) !?Reply {
    var err: []const u8 = "";
    const s = services.context.?.shared.get(io, arena) catch settings.Settings{};
    const req = (try parseChat(arena, body, .of(s.localLlm), &err)) orelse return errorReply(.bad_request, err, arena);
    var why: []const u8 = "";
    const cfg = config(arena, req.model, &why) orelse return errorReply(.service_unavailable, why, arena);
    if (req.chat.image != null and cfg.mmproj == null) return errorReply(.bad_request, "the built-in model can't read images (no vision projector)", arena);
    const model = req.model orelse modelName(cfg);
    var id_buf: [32]u8 = undefined;
    const id = completionId(&id_buf);
    const created = std.Io.Clock.real.now(io).toSeconds();

    const completion: Completion = .{ .req = req, .cfg = cfg, .model = model, .id = id, .created = created };
    const parse_tool_answer = req.tools and req.chat.request.len == 0;
    if (req.stream and !parse_tool_answer) {
        try streamChat(io, arena, request, completion);
        return null;
    }
    const generated = switch (try collectChat(io, arena, completion)) {
        .complete => |result| result,
        .failed => |reply| return reply,
    };
    if (parse_tool_answer) return toolReply(arena, request, completion, generated);
    return try completeChat(arena, completion, generated);
}

/// The model's reasoning, kept apart from the answer (`res.text`) as
/// `chatChannels` delivers it; null when it didn't reason.
const Reasoning = struct {
    arena: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    fn collect(self: *Reasoning, d: ai_stream.Delta) void {
        if (d.channel == .thinking) self.text.appendSlice(self.arena, d.text) catch {};
    }
    fn content(self: *const Reasoning) ?[]const u8 {
        return if (self.text.items.len > 0) self.text.items else null;
    }
};

/// The whole answer as one reply.
const Completion = struct {
    req: ChatRequest,
    cfg: local_llm.Config,
    model: []const u8,
    id: []const u8,
    created: i64,
};

const GeneratedChat = struct { result: local_llm.Result, reasoning: ?[]const u8 };

const CollectedChat = union(enum) {
    complete: GeneratedChat,
    failed: Reply,
};

fn collectChat(io: std.Io, arena: std.mem.Allocator, completion: Completion) !CollectedChat {
    var diag: []const u8 = "";
    var reasoning: Reasoning = .{ .arena = arena };
    const res = local_llm.chatChannels(io, gpa, arena, .{ .cfg = completion.cfg, .req = completion.req.chat, .diag = &diag }, &reasoning, Reasoning.collect) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.LocalFailed => return .{ .failed = errorReply(.internal_server_error, diag, arena) },
    };
    return .{ .complete = .{ .result = res, .reasoning = reasoning.content() } };
}

fn completeChat(arena: std.mem.Allocator, completion: Completion, generated: GeneratedChat) !Reply {
    const model = completion.model;
    const id = completion.id;
    const created = completion.created;
    const res = generated.result;
    const counted = usageFields(res);
    const msg: ToolMessage = if (res.message) |m| try templateMessage(arena, m, id) else .{ .content = res.text, .reasoning_content = generated.reasoning };
    return .{ .body = try std.json.Stringify.valueAlloc(arena, .{
        .id = id,
        .object = "chat.completion",
        .created = created,
        .model = model,
        .choices = .{.{
            .index = 0,
            .message = msg,
            .finish_reason = finishReason(msg, res),
        }},
        .usage = counted.usage,
        .timings = counted.timings,
    }, .{ .emit_null_optional_fields = false }) };
}

/// Server-sent events, one per piece of text as the runner writes it,
/// written to `request`.
const ChatEventStream = struct {
    io: std.Io,
    w: *std.http.BodyWriter,
    arena: std.mem.Allocator,
    id: []const u8,
    model: []const u8,
    created: i64,
    failed: bool = false,
    fn event(self: *@This(), delta: anytype, finish: ?[]const u8) void {
        if (self.failed) return;
        const json = std.json.Stringify.valueAlloc(self.arena, .{
            .id = self.id,
            .object = "chat.completion.chunk",
            .created = self.created,
            .model = self.model,
            .choices = .{.{ .index = 0, .delta = delta, .finish_reason = finish }},
        }, .{}) catch return;
        self.w.writer.print("data: {s}\n\n", .{json}) catch return self.fail();
        self.w.flush() catch return self.fail();
    }
    /// The client is gone: stop generating for nobody.
    fn fail(self: *@This()) void {
        self.failed = true;
        local_llm.cancel(self.io);
    }
    fn chunk(self: *@This(), d: ai_stream.Delta) void {
        switch (d.channel) {
            .answer => self.event(.{ .content = d.text }, null),
            .thinking => self.event(.{ .reasoning_content = d.text }, null),
        }
    }
};

fn streamChat(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request, completion: Completion) !void {
    const req = completion.req;
    const cfg = completion.cfg;
    const model = completion.model;
    const id = completion.id;
    const created = completion.created;
    var sse_buf: [16 * 1024]u8 = undefined;
    var bw = try request.respondStreaming(&sse_buf, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
        },
    } });
    var sse: ChatEventStream = .{ .io = io, .w = &bw, .arena = arena, .id = id, .model = model, .created = created };
    sse.event(.{ .role = "assistant", .content = "" }, null);
    if (sse.failed) return; // gone already: don't generate at all
    var diag: []const u8 = "";
    const res = local_llm.chatChannels(io, gpa, arena, .{ .cfg = cfg, .req = req.chat, .diag = &diag }, &sse, ChatEventStream.chunk) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.LocalFailed => {
            sse.event(.{ .content = "" }, "error");
            bw.writer.print("data: {{\"error\":{{\"message\":{f}}}}}\n\n", .{std.json.fmt(diag, .{})}) catch {};
            bw.writer.writeAll("data: [DONE]\n\n") catch {};
            bw.end() catch {};
            return;
        },
    };
    // Tool calls go out whole, after the text (they can't be shown before
    // they're complete).
    const msg: ToolMessage = if (res.message) |m| try templateMessage(arena, m, id) else .{};
    if (msg.tool_calls) |calls| sse.event(.{ .tool_calls = try indexedCalls(arena, calls) }, null);
    // The last chunk's delta is an empty object (`.{}` would be `[]`).
    const Empty = struct {};
    sse.event(Empty{}, finishReason(msg, res));
    if (req.include_usage) {
        // OpenAI's shape: a chunk with no choices, only the usage.
        const chunk = std.json.Stringify.valueAlloc(arena, .{
            .id = id,
            .object = "chat.completion.chunk",
            .created = created,
            .model = model,
            .choices = @as([]const Empty, &.{}),
            .usage = usageFields(res).usage,
        }, .{}) catch "";
        if (chunk.len > 0) bw.writer.print("data: {s}\n\n", .{chunk}) catch {};
    }
    bw.writer.writeAll("data: [DONE]\n\n") catch {};
    bw.end() catch {};
}

/// The OpenAI message for a tool-mode answer: `tool_calls` (arguments as
/// JSON text, ids made up) or content. Text that isn't the expected JSON
/// (cut off by max_tokens) is passed on as content.
const ToolMessage = struct {
    role: []const u8 = "assistant",
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: ?[]const ToolCall = null,
    const ToolCall = struct {
        id: []const u8,
        type: []const u8 = "function",
        function: struct { name: []const u8, arguments: []const u8 },
    };
};

/// A `Chat.request`'s answer (`Result.message`, parsed by the model's chat
/// template) as the OpenAI message, its tool calls with ids. A message it
/// can't read is passed on as content.
fn templateMessage(arena: std.mem.Allocator, message: []const u8, id: []const u8) !ToolMessage {
    const Parsed = struct {
        content: []const u8 = "",
        reasoning_content: []const u8 = "",
        tool_calls: []const struct { name: []const u8, arguments: []const u8 } = &.{},
    };
    const p = std.json.parseFromSliceLeaky(Parsed, arena, message, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .content = message };
    var calls: ?[]ToolMessage.ToolCall = null;
    if (p.tool_calls.len > 0) {
        const out = try arena.alloc(ToolMessage.ToolCall, p.tool_calls.len);
        for (p.tool_calls, out, 0..) |call, *o, i| o.* = .{
            .id = try std.fmt.allocPrint(arena, "call_{s}_{d}", .{ id["chatcmpl-".len..], i }),
            .function = .{ .name = call.name, .arguments = call.arguments },
        };
        for (out) |c| log.info("tool call: {s}", .{c.function.name});
        calls = out;
    }
    return .{
        .content = if (p.content.len > 0 or calls == null) p.content else null,
        .reasoning_content = if (p.reasoning_content.len > 0) p.reasoning_content else null,
        .tool_calls = calls,
    };
}

fn finishReason(msg: ToolMessage, res: local_llm.Result) []const u8 {
    return if (msg.tool_calls != null) "tool_calls" else if (res.truncated) "length" else "stop";
}

/// Streamed tool calls carry an index each.
const IndexedCall = struct { index: usize, id: []const u8, type: []const u8 = "function", function: struct { name: []const u8, arguments: []const u8 } };

fn indexedCalls(arena: std.mem.Allocator, calls: []const ToolMessage.ToolCall) ![]IndexedCall {
    const out = try arena.alloc(IndexedCall, calls.len);
    for (calls, out, 0..) |cl, *o, i| o.* = .{ .index = i, .id = cl.id, .function = .{ .name = cl.function.name, .arguments = cl.function.arguments } };
    return out;
}

fn toolMessage(arena: std.mem.Allocator, text: []const u8, id: []const u8) !ToolMessage {
    const parsed = std.json.parseFromSliceLeaky(ToolAnswer, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return .{ .content = text };
    if (parsed.tool_calls) |calls| if (calls.len > 0) {
        const out = try arena.alloc(ToolMessage.ToolCall, calls.len);
        for (calls, out, 0..) |call, *o, i| o.* = .{
            .id = try std.fmt.allocPrint(arena, "call_{s}_{d}", .{ id["chatcmpl-".len..], i }),
            .function = .{ .name = call.name, .arguments = try std.json.Stringify.valueAlloc(arena, call.arguments, .{}) },
        };
        return .{ .tool_calls = out };
    };
    return .{ .content = parsed.answer orelse "" };
}

/// Tools: the whole answer, then one reply (a stream gets it as one chunk:
/// tool calls can't be shown before they're complete).
fn toolReply(arena: std.mem.Allocator, request: *std.http.Server.Request, completion: Completion, generated: GeneratedChat) !?Reply {
    const req = completion.req;
    const model = completion.model;
    const id = completion.id;
    const created = completion.created;
    const res = generated.result;
    var msg = try toolMessage(arena, res.text, id);
    msg.reasoning_content = generated.reasoning;
    const finish: []const u8 = if (msg.tool_calls != null) "tool_calls" else if (res.truncated) "length" else "stop";
    if (msg.tool_calls) |calls| {
        for (calls) |c| log.info("tool call: {s}", .{c.function.name});
    } else log.info("tool turn answered without a call", .{});
    const counted = usageFields(res);
    if (!req.stream) return .{ .body = try std.json.Stringify.valueAlloc(arena, .{
        .id = id,
        .object = "chat.completion",
        .created = created,
        .model = model,
        .choices = .{.{ .index = 0, .message = msg, .finish_reason = finish }},
        .usage = counted.usage,
        .timings = counted.timings,
    }, .{ .emit_null_optional_fields = false }) };

    var sse_buf: [16 * 1024]u8 = undefined;
    var bw = try request.respondStreaming(&sse_buf, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
        },
    } });
    const indexed: []const IndexedCall = if (msg.tool_calls) |calls| try indexedCalls(arena, calls) else &.{};
    const Delta = struct { role: []const u8 = "assistant", content: ?[]const u8 = null, reasoning_content: ?[]const u8 = null, tool_calls: ?[]const IndexedCall = null };
    const chunk = try std.json.Stringify.valueAlloc(arena, .{
        .id = id,
        .object = "chat.completion.chunk",
        .created = created,
        .model = model,
        .choices = .{.{ .index = 0, .delta = Delta{ .content = msg.content, .reasoning_content = msg.reasoning_content, .tool_calls = if (msg.tool_calls != null) indexed else null }, .finish_reason = finish }},
    }, .{ .emit_null_optional_fields = false });
    bw.writer.print("data: {s}\n\ndata: [DONE]\n\n", .{chunk}) catch {};
    bw.end() catch {};
    return null;
}

// ---- discovery ------------------------------------------------------------------------

/// Where the discovery file lives (src/model_discovery.zig owns the path
/// and the reading).
pub const discoveryPath = @import("model_discovery.zig").path;

/// Write the discovery file for the server at `url` (atomically). Never
/// fails: problems are logged.
pub fn writeDiscovery(io: std.Io, env: *const std.process.Environ.Map, url: []const u8, stt_model: []const u8) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = discoveryPath(arena, env) orelse return log.warn("no place for the discovery file", .{});
    var why: []const u8 = "";
    const cfg = config(arena, null, &why);
    const stt_ready = models.isDownloaded(io, gpa, stt_model);
    const body = std.json.Stringify.valueAlloc(arena, .{
        .version = 1,
        .app = "GhostPen",
        .pid = currentPid(),
        .url = url,
        .capabilities = .{
            .chat = cfg != null,
            .vision = if (cfg) |c| c.mmproj != null else false,
            .embeddings = if (cfg) |c| c.embed_model != null else false,
            .stt = stt_ready,
        },
        .models = .{
            .chat = if (cfg) |c| modelName(c) else "",
            .embeddings = if (cfg) |c| (embedName(c) orelse "") else "",
            .stt = stt_model,
        },
        .updated = std.Io.Clock.real.now(io).toSeconds(),
    }, .{ .whitespace = .indent_2 }) catch return;
    const dir_path = std.fs.path.dirname(path) orelse return;
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| return log.warn("discovery dir {s}: {s}", .{ dir_path, @errorName(err) });
    // A temporary file renamed over it: a reader never sees half a file. Its
    // name is this process's, should another app write at the same time.
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| return log.warn("discovery dir {s}: {s}", .{ dir_path, @errorName(err) });
    defer dir.close(io);
    const tmp = std.fmt.allocPrint(arena, "{s}.{d}.tmp", .{ std.fs.path.basename(path), currentPid() }) catch return;
    dir.writeFile(io, .{ .sub_path = tmp, .data = body }) catch |err| return log.warn("discovery file {s}: {s}", .{ path, @errorName(err) });
    dir.rename(tmp, dir, std.fs.path.basename(path), io) catch |err| {
        dir.deleteFile(io, tmp) catch {};
        return log.warn("discovery file {s}: {s}", .{ path, @errorName(err) });
    };
    log.info("model service announced in {s}", .{path});
}

fn currentPid() i64 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else std.c.getpid();
}

/// Remove the discovery file if it's ours (at exit).
pub fn removeDiscovery(io: std.Io, env: *const std.process.Environ.Map) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = discoveryPath(arena, env) orelse return;
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch return;
    const Pid = struct { pid: i64 = 0 };
    const parsed = std.json.parseFromSliceLeaky(Pid, arena, data, .{ .ignore_unknown_fields = true }) catch return;
    if (parsed.pid == currentPid()) std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "metrics: totals, rates, the last request" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const snap: metrics.Snapshot = .{
        .requests = 3,
        .failed_requests = 1,
        .prompt_tokens = 300,
        .prompt_ms = 600,
        .gen_tokens = 450,
        .gen_ms = 3000,
        .last = .{ .usage = .{ .prompt_tokens = 100, .prompt_ms = 200, .gen_tokens = 150, .gen_ms = 1000 }, .finished = 1759620000 },
    };
    const body = try metricsBody(arena_state.allocator(), snap, null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), body, .{});
    const o = v.object;
    // A whole-number rate serializes as an integer ("500", not "5e2"): read
    // either number form.
    const asNum = struct {
        fn f(x: std.json.Value) f64 {
            return switch (x) {
                .integer => |n| @floatFromInt(n),
                .float => |fl| fl,
                else => unreachable,
            };
        }
    }.f;
    try std.testing.expectEqual(@as(i64, 3), o.get("requests").?.integer);
    try std.testing.expectEqual(@as(i64, 1), o.get("failed_requests").?.integer);
    try std.testing.expectEqual(@as(f64, 500), asNum(o.get("prompt_tokens_second").?));
    try std.testing.expectEqual(@as(f64, 150), asNum(o.get("gen_tokens_second").?));
    try std.testing.expect(!o.get("loaded").?.bool); // the runner isn't up in a test
    const last = o.get("last").?.object;
    try std.testing.expectEqual(@as(i64, 1759620000), last.get("finished").?.integer);
    try std.testing.expectEqual(@as(f64, 150), asNum(last.get("gen_tokens_second").?));
    try std.testing.expect(o.get("in_flight") == null); // nothing running: omitted
}

test "chat request keeps the selected model" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var err: []const u8 = "";
    const req = (try parseChat(arena_state.allocator(), "{\"model\":\"qwen3.5-4b\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}", .of(.{}), &err)).?;
    try std.testing.expectEqualStrings("qwen3.5-4b", req.model.?);
}

test "tools: schema, guide, transcript and the answer as tool_calls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: []const u8 = "";
    const req = (try parseChat(arena,
        \\{"tools":[{"type":"function","function":{"name":"search_moments","description":"Search the footage",
        \\  "parameters":{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}}}],
        \\ "messages":[{"role":"system","content":"You write scripts."},
        \\  {"role":"user","content":"Find a dog"},
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"search_moments","arguments":"{\"query\":\"dog\"}"}}]},
        \\  {"role":"tool","tool_call_id":"c1","content":"2 moments found"}]}
    , .of(.{}), &err)).?;
    try std.testing.expect(req.tools);
    // No image: the model's own template takes the request as it is.
    try std.testing.expect(std.mem.indexOf(u8, req.chat.request, "\"search_moments\"") != null);
    try std.testing.expectEqualStrings("", req.chat.schema);
    try std.testing.expectEqualStrings("You write scripts.", req.chat.system);
    try std.testing.expect(std.mem.indexOf(u8, req.chat.user, "User: Find a dog") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.chat.user, "Assistant called tools: [{\"name\":\"search_moments\",\"arguments\":{\"query\":\"dog\"}}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.chat.user, "Tool result (search_moments):\n2 moments found") != null);
    // The image path's guide and grammar (the schema converts).
    const tools = (try std.json.parseFromSliceLeaky(std.json.Value, arena, req.chat.request, .{})).object.get("tools").?.array.items;
    try std.testing.expect(std.mem.indexOf(u8, try parsed_chat.toolGuide(arena, tools, .auto), "search_moments: Search the footage") != null);
    const g = try oriel.llama.jsonSchemaToGrammar(arena, try parsed_chat.toolSchema(arena, tools, .auto), null);
    try std.testing.expect(std.mem.indexOf(u8, g, "search_moments") != null);

    const calls = try toolMessage(arena, "{\"tool_calls\":[{\"name\":\"search_moments\",\"arguments\":{\"query\":\"cat\"}}]}", "chatcmpl-abc");
    try std.testing.expectEqualStrings("search_moments", calls.tool_calls.?[0].function.name);
    try std.testing.expectEqualStrings("{\"query\":\"cat\"}", calls.tool_calls.?[0].function.arguments);
    try std.testing.expectEqualStrings("call_abc_0", calls.tool_calls.?[0].id);
    const answer = try toolMessage(arena, "{\"answer\":\"Here it is.\"}", "chatcmpl-abc");
    try std.testing.expectEqualStrings("Here it is.", answer.content.?);
    try std.testing.expect(answer.tool_calls == null);
}
