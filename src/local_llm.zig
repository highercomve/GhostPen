//! The built-in model: the client of GhostPen's own runner (`llm_helper.zig`).
//!
//! The runner is GhostPen's executable in helper mode, started on the first
//! request with the chosen model, kept loaded between requests (a menu
//! action shouldn't pay the load time) and stopped after `idle_minutes`
//! without use, or when the model or its settings change. Plain std: the CLI
//! uses it too.
//!
//! Two runners, each started only when needed and stopped on its own: one
//! for chat (the model and its vision projector), one for embeddings (a small
//! model: a search never loads the chat model). A request's `keep_alive_ms`
//! (the model service's `keep_alive`) overrides the idle time: 0 stops the
//! runner as soon as it answers.

const std = @import("std");
const runner_process = @import("model_runner_process.zig");
const process_deadline = @import("runner_deadline.zig");
const types = @import("local_llm_types.zig");
const Deadline = process_deadline.Deadline;
const diagnostics = @import("runner_diagnostics.zig");
const metrics = @import("metrics.zig");
const ai_stream = @import("ai_stream.zig");
const chat_format = @import("chat_format.zig");

const log = std.log.scoped(.local_llm);

pub const Config = types.Config;
pub const Chat = types.Chat;
pub const Cancellation = types.Cancellation;
pub const Sampling = types.Sampling;
pub const Result = types.Result;
pub const Error = types.Error;

/// The model load may read gigabytes from a cold disk.
const load_timeout_ms = 10 * 60 * 1000;
/// One answer, however slow the machine: then it's stopped (and the helper
/// killed if it doesn't stop). Long enough for a 128k-token prompt to be read
/// on a slow machine; when it fires, the request is cancelled first, which
/// returns the text generated so far.
const generate_timeout_ms = 15 * 60 * 1000;
/// Text the helper accepts in one request.
const max_request_bytes = 240 * 1024;

/// Whether a request without a whole conversation (`request`) is past
/// `max_request_bytes`: a selection to rewrite or answer. An agent's
/// conversation also carries a folded copy in `system`/`user`, but the model
/// reads `request`, which only the context limits.
fn selectionTooLong(req: anytype) bool {
    return req.request.len == 0 and req.system.len + req.user.len > max_request_bytes;
}

test selectionTooLong {
    const big = "x" ** (max_request_bytes + 1);
    const Req = struct { system: []const u8 = "", user: []const u8 = "", request: []const u8 = "" };
    try std.testing.expect(selectionTooLong(Req{ .user = big }));
    try std.testing.expect(!selectionTooLong(Req{ .user = "short" }));
    // An agent's long conversation: the folded copy doesn't count.
    try std.testing.expect(!selectionTooLong(Req{ .user = big, .request = "{\"messages\":[]}" }));
}
/// A request line with an image in base64 (the helper's line buffer is 32 MiB).
const max_image_line_bytes = 30 * 1024 * 1024;

const Runner = struct {
    child: @import("process_tree.zig"),
    /// What it was started with (compared to decide on a restart).
    key: []u8,
    stdout_buf: []u8,
    reader: std.Io.File.Reader,
    stdin_buf: [4096]u8 = undefined,
    stdin: std.Io.File.Writer,
    stderr_thread: ?std.Thread = null,
    gpu: []u8,
    ctx: u32,
    next_id: u64 = 1,
    last_used: std.Io.Clock.Timestamp,
    idle_minutes: u32,
    /// A request's keep_alive: this long after the last answer, not
    /// `idle_minutes`.
    idle_override_ms: ?u64 = null,
    /// The context it was started with (what it got can be less: the helper
    /// shortens it so the model fits on the GPU, and halves it when the
    /// memory runs out).
    requested_ctx: u32 = 0,
};

/// A runner started for `cfg` serves it: at least the context asked for,
/// and what it got is at least the shortest `cfg` takes.
fn serves(r: *const Runner, cfg: Config) bool {
    return r.requested_ctx >= cfg.ctx and r.ctx >= cfg.min_ctx;
}

test serves {
    var r: Runner = undefined;
    r.requested_ctx = 131072;
    r.ctx = 65536; // shortened to fit the GPU
    try std.testing.expect(serves(&r, .{ .exe = "", .model = "", .ctx = 131072 }));
    try std.testing.expect(serves(&r, .{ .exe = "", .model = "", .ctx = 65536, .min_ctx = 65536 }));
    // A prompt that didn't fit: the whole context, split if it must be.
    try std.testing.expect(!serves(&r, .{ .exe = "", .model = "", .ctx = 131072, .min_ctx = 131072 }));
    try std.testing.expect(!serves(&r, .{ .exe = "", .model = "", .ctx = 262144 }));
}

/// The helper's answer to a prompt longer than its context (llm_helper's
/// `evalText`).
const too_long_for_context = "The text is too long for the built-in model's context";

/// One runner's state: chat or embeddings.
const Slot = struct {
    name: []const u8,
    mutex: std.Io.Mutex = .init,
    runner: ?*Runner = null,
    /// Serializes writes to the runner's stdin (a cancel can come from another thread).
    stdin_mutex: std.Io.Mutex = .init,
    stdin_writer: ?*std.Io.File.Writer = null,
    active_cancellation: ?Cancellation = null,
    stop_mutex: std.Io.Mutex = .init,
    stop_handle: ?@import("process_tree.zig").Stop = null,
    busy: std.atomic.Value(bool) = .init(false),
    is_loaded: std.atomic.Value(bool) = .init(false),
    /// The last lines llama.cpp wrote to stderr, for error messages.
    stderr_tail: diagnostics.Tail = .{},
};

var chat_slot: Slot = .{ .name = "built-in model" };
var embed_slot: Slot = .{ .name = "embedding model" };
var watchdog: ?std.Thread = null;
var gpa_global: std.mem.Allocator = undefined;

/// The chat runner's configuration (no embedding model).
fn chatConfig(cfg: Config) Config {
    var c = cfg;
    c.embed_model = null;
    return c;
}

/// The embedding runner's configuration (the embedding model only).
fn embedConfig(cfg: Config) Config {
    var c = cfg;
    c.model = "";
    c.mmproj = null;
    return c;
}

/// After an answer: the request's keep_alive (0: stop the runner now).
fn keepAlive(io: std.Io, s: *Slot, r: *Runner, keep_ms: ?u64) void {
    const ms = keep_ms orelse return;
    if (ms == 0) return stop(io, s);
    r.idle_override_ms = ms;
}

/// What a runner was started with, except the context size (a runner with
/// at least the context a request needs serves it: `ensure`).
fn keyOf(arena: std.mem.Allocator, cfg: Config) ![]u8 {
    return std.fmt.allocPrint(arena, "{s}\x00{s}\x00{s}\x00{s}\x00{}\x00{}\x00{s}\x00{s}", .{ cfg.exe, cfg.model, cfg.mmproj orelse "", cfg.embed_model orelse "", cfg.gpu, cfg.moe_pct, cfg.kv_type, cfg.flash_attn });
}

/// Run one chat request; `on_chunk(ctx, delta)` for each piece of visible text.
pub const ChatInput = struct {
    cfg: Config,
    req: Chat,
    diag: *[]const u8,
};

pub fn chat(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    input: ChatInput,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), []const u8) void,
) Error!Result {
    return chatImpl(false, .{ .io = io, .gpa = gpa, .arena = arena }, input, ctx, on_chunk);
}

/// Unfiltered helper output with producer-declared initial channel. The same
/// normalizer as remote SSE emits explicit channels before reaching the UI.
pub fn chatChannels(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    input: ChatInput,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), ai_stream.Delta) void,
) Error!Result {
    return chatImpl(true, .{ .io = io, .gpa = gpa, .arena = arena }, input, ctx, on_chunk);
}

fn chatImpl(
    comptime channels: bool,
    resources: Resources,
    input: ChatInput,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), if (channels) ai_stream.Delta else []const u8) void,
) Error!Result {
    const io = resources.io;
    const gpa = resources.gpa;
    const arena = resources.arena;
    const cfg = input.cfg;
    const req = input.req;
    const diag = input.diag;
    var retry_full = false;
    return chatOnce(channels, .{ .io = io, .gpa = gpa, .arena = arena }, .{ .cfg = cfg, .req = req, .diag = diag }, ctx, on_chunk, .{ .full_ctx = false, .retry_full = &retry_full }) catch |err| {
        if (!retry_full) return err;
        log.info("the prompt needs more than the shortened context: restarting the built-in model with all of it", .{});
        return chatOnce(channels, .{ .io = io, .gpa = gpa, .arena = arena }, .{ .cfg = cfg, .req = req, .diag = diag }, ctx, on_chunk, .{ .full_ctx = true, .retry_full = &retry_full });
    };
}

/// One try of `chatImpl`; `full_ctx`: the runner gets the whole context
/// even if the model then doesn't fit the GPU. Sets `retry_full` when the
/// prompt didn't fit a context the runner shortened (nothing was answered).
const ChatRetry = struct {
    full_ctx: bool,
    retry_full: *bool,
};

pub const Resources = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
};

fn chatOnce(
    comptime channels: bool,
    resources: Resources,
    input: ChatInput,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), if (channels) ai_stream.Delta else []const u8) void,
    retry: ChatRetry,
) Error!Result {
    const io = resources.io;
    const gpa = resources.gpa;
    const arena = resources.arena;
    const cfg = input.cfg;
    const req = input.req;
    const diag = input.diag;
    const full_ctx = retry.full_ctx;
    const retry_full = retry.retry_full;
    const s = &chat_slot;
    if (req.observer) |o| o.emit(.{ .stage = .waiting });
    lockChat(io, s, req.cancellation) catch {
        diag.* = "Cancelled.";
        return error.LocalFailed;
    };
    defer s.mutex.unlock(io);
    s.busy.store(true, .release);
    defer s.busy.store(false, .release);

    if (req.cancellation) |ticket| if (ticket.cancelled()) {
        diag.* = "Cancelled.";
        return error.LocalFailed;
    };
    try validateChat(cfg, req, diag);
    const ready = try prepareChat(.{ .io = io, .gpa = gpa, .arena = arena, .cfg = cfg, .req = req, .diag = diag }, full_ctx);
    const r = ready.runner;
    const id = r.next_id;
    r.next_id += 1;
    const line_out = try chatLine(arena, id, req, channels, diag);
    defer if (req.cancellation != null) {
        s.stdin_mutex.lockUncancelable(io);
        s.active_cancellation = null;
        s.stdin_mutex.unlock(io);
    };
    writeLine(io, s, r, line_out, req.cancellation) catch |err| {
        if (err == error.RequestCancelled) {
            diag.* = "Cancelled.";
            return error.LocalFailed;
        }
        metrics.requestFailed(io);
        return lost(io, s, arena, diag);
    };

    // Too slow: ask it to stop, then kill it.
    var deadline: Deadline = .{ .child = &r.child, .cancellation = .{ .after_ms = generate_timeout_ms, .callback = &cancel }, .kill_after_ms = generate_timeout_ms + 30_000 };
    deadline.start(io);
    defer deadline.finish();

    var response: ChatResponse = .{
        .io = io,
        .arena = arena,
        .r = r,
        .s = s,
        .diag = diag,
        .observed = ready.observed,
        .observer = req.observer,
        .keep_alive_ms = req.keep_alive_ms,
        .deadline = &deadline,
        .normalized = ai_stream.Stream.init(arena, null),
        .template_request = req.request.len > 0,
        .full_ctx = full_ctx,
        .retry_full = retry_full,
    };
    return response.read(id, channels, ctx, on_chunk);
}

fn lockChat(io: std.Io, slot: *Slot, cancellation: ?Cancellation) !void {
    const ticket = cancellation orelse return slot.mutex.lock(io);
    while (!slot.mutex.tryLock()) {
        if (ticket.cancelled()) return error.RequestCancelled;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

fn validateChat(cfg: Config, req: Chat, diag: *[]const u8) Error!void {
    // Before loading anything (escaping only makes the line longer). An
    // agent's whole conversation (`request`) can be far longer than a
    // selection: the context is its limit.
    if (req.request.len > max_image_line_bytes) {
        diag.* = "The conversation is too long for the built-in model.";
        return error.LocalFailed;
    }
    if (selectionTooLong(req)) {
        diag.* = "The text is too long for the built-in model (about 200 KB at most): select less.";
        return error.LocalFailed;
    }
    if (req.image) |img| if (std.base64.standard.Encoder.calcSize(img.len) + req.system.len + req.user.len > max_image_line_bytes) {
        diag.* = "The image is too large for the built-in model.";
        return error.LocalFailed;
    };
    if (req.image != null and cfg.mmproj == null) {
        diag.* = "This built-in model can't read images: download its image projector in Settings → Built-in models, or pick a model that has one.";
        return error.LocalFailed;
    }
}

const ChatSetup = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    cfg: Config,
    req: Chat,
    diag: *[]const u8,
};

const ReadyChat = struct { runner: *Runner, observed: @import("ai_observer.zig").Stats };

fn prepareChat(setup: ChatSetup, full_ctx: bool) Error!ReadyChat {
    const io = setup.io;
    const arena = setup.arena;
    const req = setup.req;
    const s = &chat_slot;
    var ccfg = chatConfig(setup.cfg);
    if (req.ctx) |n| {
        ccfg.ctx = @max(ccfg.ctx, n);
        ccfg.min_ctx = n;
    }
    if (full_ctx) ccfg.min_ctx = @max(ccfg.min_ctx, ccfg.ctx);
    const reused = if (s.runner) |r| std.mem.eql(u8, r.key, try keyOf(arena, ccfg)) and serves(r, ccfg) else false;
    if (!reused) if (req.observer) |o| o.emit(.{ .stage = .loading_model, .stats = .{ .model = std.fs.path.basename(ccfg.model) } });
    const load_began = std.Io.Clock.awake.now(io);
    const r = try ensure(io, s, setup.gpa, arena, ccfg, setup.diag);
    const observed: @import("ai_observer.zig").Stats = .{
        .model = std.fs.path.basename(ccfg.model),
        .backend = r.gpu,
        .contextTokens = r.ctx,
        .loadMs = if (reused) 0 else @intCast(@max(load_began.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0)),
    };
    if (req.observer) |o| o.emit(.{ .stage = .prefilling, .stats = observed });
    metrics.requestStarted(io, std.fs.path.basename(ccfg.model), r.gpu, r.ctx);
    return .{ .runner = r, .observed = observed };
}

fn chatLine(arena: std.mem.Allocator, id: u64, req: Chat, channels: bool, diag: *[]const u8) Error![]u8 {
    const image_b64: []const u8 = if (req.image) |img| blk: {
        const enc = std.base64.standard.Encoder;
        const out = try arena.alloc(u8, enc.calcSize(img.len));
        break :blk enc.encode(out, img);
    } else "";
    const line_out = try std.json.Stringify.valueAlloc(arena, .{
        .id = id,
        .cmd = "chat",
        .system = req.system,
        .user = req.user,
        .max_tokens = req.max_tokens,
        .temperature = req.temperature,
        .sampling = req.sampling,
        .think = req.think,
        .channels = channels,
        .image = image_b64,
        .schema = req.schema,
        .request = req.request,
    }, .{});
    if ((image_b64.len > 0 or req.request.len > 0) and line_out.len > max_image_line_bytes) {
        diag.* = "The image is too large for the built-in model.";
        return error.LocalFailed;
    }
    if (image_b64.len == 0 and req.request.len == 0 and line_out.len > max_request_bytes) {
        diag.* = "The text is too long for the built-in model (about 200 KB at most): select less.";
        return error.LocalFailed;
    }
    return line_out;
}

fn writeLine(io: std.Io, s: *Slot, r: *Runner, line_out: []const u8, cancellation: ?Cancellation) !void {
    s.stdin_mutex.lockUncancelable(io);
    defer s.stdin_mutex.unlock(io);
    if (cancellation) |ticket| if (ticket.cancelled()) return error.RequestCancelled;
    s.active_cancellation = cancellation;

    const w = &r.stdin.interface;
    try w.writeAll(line_out);
    try w.writeByte('\n');
    try w.flush();
}

const ChatLine = struct {
    id: u64 = 0,
    delta: ?[]const u8 = null,
    format: ?chat_format.Format = null,
    initial_thinking: bool = false,
    done: bool = false,
    @"error": ?[]const u8 = null,
    truncated: bool = false,
    cancelled: bool = false,
    prompt_tokens: u64 = 0,
    gen_tokens: u64 = 0,
    prompt_ms: u64 = 0,
    gen_ms: u64 = 0,
    cached_tokens: u64 = 0,
    processed_tokens: ?u64 = null,
    stage: ?[]const u8 = null,
    // A `request`'s answer: what each token added, then the message.
    reasoning: ?[]const u8 = null,
    content: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

const ChatResponse = struct {
    const Self = @This();
    io: std.Io,
    arena: std.mem.Allocator,
    s: *Slot,
    r: *Runner,
    diag: *[]const u8,
    observed: @import("ai_observer.zig").Stats,
    observer: @FieldType(Chat, "observer"),
    keep_alive_ms: @FieldType(Chat, "keep_alive_ms"),
    template_request: bool,
    full_ctx: bool,
    retry_full: *bool,
    deadline: *Deadline,
    text: std.ArrayList(u8) = .empty,
    normalized: ai_stream.Stream,
    have_channel: bool = false,

    fn read(self: *Self, id: u64, comptime channels: bool, ctx: anytype, comptime on_chunk: fn (@TypeOf(ctx), if (channels) ai_stream.Delta else []const u8) void) Error!Result {
        while (true) {
            const line = (self.r.reader.interface.takeDelimiter('\n') catch null) orelse {
                self.deadline.finish();
                metrics.requestFailed(self.io);
                if (self.deadline.timed_out.load(.acquire)) {
                    stop(self.io, self.s);
                    self.diag.* = "The built-in model took too long and was stopped.";
                    return error.LocalFailed;
                }
                return lost(self.io, self.s, self.arena, self.diag);
            };
            const msg = std.json.parseFromSliceLeaky(ChatLine, self.arena, line, .{ .ignore_unknown_fields = true }) catch continue;
            // Id 0: an error about a request it couldn't read (only one runs at a time).
            if (msg.id != id and !(msg.id == 0 and msg.@"error" != null)) continue;
            if (msg.@"error") |e| return self.reportError(e);
            if (channels) if (msg.format) |format| {
                try self.setFormat(format, msg.initial_thinking);
                continue;
            };
            if (msg.reasoning != null or msg.content != null) {
                try self.appendTemplateDelta(msg, channels, ctx, on_chunk);
                if (!msg.done) continue;
            }
            if (!msg.done and msg.delta == null) {
                self.reportProgress(msg);
                continue;
            }
            if (msg.delta) |d| try self.appendDelta(d, channels, ctx, on_chunk);
            if (msg.done) return self.finish(msg, channels, ctx, on_chunk);
        }
    }

    fn reportError(self: *Self, e: []const u8) Error {
        self.diag.* = self.arena.dupe(u8, e) catch return error.OutOfMemory;
        self.r.last_used = .now(self.io, .awake);
        // The runner shortened its context to fit the GPU, and this
        // prompt needs more: once more with the whole context.
        if (!self.full_ctx and self.r.ctx < self.r.requested_ctx and std.mem.startsWith(u8, e, too_long_for_context)) {
            self.retry_full.* = true;
            return error.LocalFailed;
        }
        metrics.requestFailed(self.io);
        return error.LocalFailed;
    }

    fn setFormat(self: *Self, format: chat_format.Format, initial_thinking: bool) Error!void {
        const rfmt = chat_format.reasoning(format);
        if (self.have_channel or (initial_thinking and rfmt == null)) {
            self.deadline.finish();
            stop(self.io, self.s);
            self.diag.* = "Invalid model channel metadata.";
            return error.LocalFailed;
        }
        self.normalized = ai_stream.Stream.init(self.arena, if (initial_thinking) rfmt else null);
        self.have_channel = true;
    }

    fn appendTemplateDelta(self: *Self, msg: ChatLine, comptime channels: bool, ctx: anytype, comptime on_chunk: fn (@TypeOf(ctx), if (channels) ai_stream.Delta else []const u8) void) Error!void {
        // Already split by the model's template: no channels to find.
        if (msg.reasoning) |t| if (channels) on_chunk(ctx, .{ .channel = .thinking, .text = t });
        if (msg.content) |t| {
            try self.text.appendSlice(self.arena, t);
            on_chunk(ctx, if (channels) .{ .channel = .answer, .text = t } else t);
        }
    }

    fn reportProgress(self: *Self, msg: ChatLine) void {
        // The runner's progress line (the prompt's size, then the speed
        // while generating): only the in-flight stats change.
        metrics.requestProgress(self.io, .{
            .prompt_tokens = msg.prompt_tokens,
            .prompt_ms = msg.prompt_ms,
            .gen_tokens = msg.gen_tokens,
            .gen_ms = msg.gen_ms,
        });
        self.observed.promptTokens = msg.prompt_tokens;
        self.observed.cachedTokens = msg.cached_tokens;
        self.observed.evaluatedTokens = (msg.processed_tokens orelse msg.prompt_tokens) -| msg.cached_tokens;
        self.observed.prefillMs = msg.prompt_ms;
        self.observed.generatedTokens = msg.gen_tokens;
        self.observed.generationMs = msg.gen_ms;
        const prefilling = if (msg.stage) |stage| std.mem.eql(u8, stage, "prefilling") else false;
        if (self.observer) |o| o.emit(.{ .stage = if (prefilling) .prefilling else .generating, .stats = self.observed, .prefilledTokens = msg.processed_tokens });
    }

    fn appendDelta(self: *Self, d: []const u8, comptime channels: bool, ctx: anytype, comptime on_chunk: fn (@TypeOf(ctx), if (channels) ai_stream.Delta else []const u8) void) Error!void {
        if (channels) {
            if (!self.have_channel) {
                self.deadline.finish();
                stop(self.io, self.s);
                self.diag.* = "The model runner did not declare its output channel.";
                return error.LocalFailed;
            }
            self.normalized.feed(d, ctx, on_chunk) catch |err| {
                self.deadline.finish();
                stop(self.io, self.s);
                if (err == error.OutOfMemory) return error.OutOfMemory;
                self.diag.* = ai_stream.limit_message;
                return error.LocalFailed;
            };
        } else {
            try self.text.appendSlice(self.arena, d);
            on_chunk(ctx, d);
        }
    }

    fn finish(self: *Self, msg: ChatLine, comptime channels: bool, ctx: anytype, comptime on_chunk: fn (@TypeOf(ctx), if (channels) ai_stream.Delta else []const u8) void) Error!Result {
        self.observed.promptTokens = msg.prompt_tokens;
        self.observed.cachedTokens = msg.cached_tokens;
        self.observed.evaluatedTokens = msg.prompt_tokens -| msg.cached_tokens;
        self.observed.prefillMs = msg.prompt_ms;
        self.observed.generatedTokens = msg.gen_tokens;
        self.observed.generationMs = msg.gen_ms;
        self.observed.requests = 1;
        if (self.observer) |o| o.emit(.{ .stage = .complete, .stats = self.observed, .prefilledTokens = msg.prompt_tokens });
        if (channels) (if (msg.cancelled or msg.truncated) self.normalized.cancel(ctx, on_chunk) else self.normalized.finish(ctx, on_chunk)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.diag.* = ai_stream.limit_message;
            return error.LocalFailed;
        };
        self.r.last_used = .now(self.io, .awake);
        // The generation speed, for the log: what to blame when a big
        // model crawls (GPU layers, expert offload, context size).
        if (msg.gen_ms >= 100 and msg.gen_tokens > 0) {
            log.info("built-in model: {d} tokens in {d} ms ({d:.1} tok/self.s); prompt {d} tokens in {d} ms", .{
                msg.gen_tokens, msg.gen_ms, @as(f64, @floatFromInt(msg.gen_tokens)) * 1000.0 / @as(f64, @floatFromInt(msg.gen_ms)), msg.prompt_tokens, msg.prompt_ms,
            });
        }
        metrics.requestDone(self.io, std.Io.Clock.real.now(self.io).toSeconds(), .{
            .prompt_tokens = msg.prompt_tokens,
            .gen_tokens = msg.gen_tokens,
            .prompt_ms = msg.prompt_ms,
            .gen_ms = msg.gen_ms,
        });
        if (msg.cancelled and self.deadline.timed_out.load(.acquire)) {
            self.diag.* = "The built-in model took too long (over 15 minutes) and was stopped.";
            return error.LocalFailed;
        }
        self.deadline.finish(); // before a keep_alive of 0 kills the runner
        keepAlive(self.io, self.s, self.r, self.keep_alive_ms);
        return .{
            .text = if (channels and !self.template_request) self.normalized.answer.items else self.text.items,
            .truncated = msg.truncated,
            .cancelled = msg.cancelled,
            .prompt_tokens = msg.prompt_tokens,
            .gen_tokens = msg.gen_tokens,
            .prompt_ms = msg.prompt_ms,
            .gen_ms = msg.gen_ms,
            .message = msg.message,
        };
    }
};

/// What the runner says about a batch of embeddings, beside the vectors.
pub const EmbedInfo = struct {
    /// The file's name without `.gguf`.
    model: []const u8 = "",
    /// Each text's length in the model's tokens (empty from an old runner).
    tokens: []const usize = &.{},
    /// Each text: only its first `n_ctx` tokens were read.
    truncated: []const bool = &.{},
    /// The tokens the model reads of one text.
    n_ctx: usize = 0,
    /// "sha256:<hex>" of the model file ("" when unknown).
    digest: []const u8 = "",
    /// Set when `reject_overflow` refused the request: the text that is
    /// too long.
    overflow: ?Overflow = null,

    pub const Overflow = struct { index: usize = 0, tokens: usize = 0, n_ctx: usize = 0 };
};

/// Embed `texts` with the runner's embedding model (`cfg.embed_model`), one
/// L2-normalized vector each; what the runner reports about them in `info`.
/// A text longer than the model reads is embedded from its start, or, with
/// `reject_overflow`, fails the request (`info.overflow` names it). Results
/// point into `arena`.
pub const EmbeddingInput = struct {
    texts: []const []const u8,
    reject_overflow: bool,
    info: *EmbedInfo,
    keep_alive_ms: ?u64,
    diag: *[]const u8,
};

pub fn embed(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    cfg: Config,
    input: EmbeddingInput,
) Error![]const []const f32 {
    const texts = input.texts;
    const reject_overflow = input.reject_overflow;
    const info = input.info;
    const keep_alive_ms = input.keep_alive_ms;
    const diag = input.diag;
    if (cfg.embed_model == null) {
        diag.* = "No embedding model is set up.";
        return error.LocalFailed;
    }
    const s = &embed_slot;
    s.mutex.lockUncancelable(io);
    defer s.mutex.unlock(io);
    s.busy.store(true, .release);
    defer s.busy.store(false, .release);
    const r = try ensure(io, s, gpa, arena, embedConfig(cfg), diag);
    const id = r.next_id;
    r.next_id += 1;
    const line_out = try std.json.Stringify.valueAlloc(arena, .{ .id = id, .cmd = "embed", .texts = texts, .reject_overflow = reject_overflow }, .{});
    {
        s.stdin_mutex.lockUncancelable(io);
        defer s.stdin_mutex.unlock(io);
        const w = &r.stdin.interface;
        w.writeAll(line_out) catch return lost(io, s, arena, diag);
        w.writeByte('\n') catch return lost(io, s, arena, diag);
        w.flush() catch return lost(io, s, arena, diag);
    }
    // A runner that hangs is killed (a cancel only reaches the chat runner).
    var deadline: Deadline = .{ .child = &r.child, .kill_after_ms = generate_timeout_ms };
    deadline.start(io);
    defer deadline.finish();
    const Line = struct {
        id: u64 = 0,
        done: bool = false,
        @"error": ?[]const u8 = null,
        embeddings: []const []const f32 = &.{},
        model: []const u8 = "",
        tokens: []const usize = &.{},
        truncated: []const bool = &.{},
        n_ctx: usize = 0,
        digest: []const u8 = "",
        overflow: ?EmbedInfo.Overflow = null,
    };
    while (true) {
        const line = (r.reader.interface.takeDelimiter('\n') catch null) orelse {
            deadline.finish();
            if (deadline.timed_out.load(.acquire)) {
                stop(io, s);
                diag.* = "The embedding model took too long and was stopped.";
                return error.LocalFailed;
            }
            return lost(io, s, arena, diag);
        };
        const msg = std.json.parseFromSliceLeaky(Line, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (msg.id != id and !(msg.id == 0 and msg.@"error" != null)) continue;
        r.last_used = .now(io, .awake);
        if (msg.@"error") |e| {
            diag.* = try arena.dupe(u8, e);
            info.overflow = msg.overflow;
            return error.LocalFailed;
        }
        if (msg.done) {
            info.* = .{ .model = msg.model, .tokens = msg.tokens, .truncated = msg.truncated, .n_ctx = msg.n_ctx, .digest = msg.digest };
            deadline.finish(); // before a keep_alive of 0 kills the runner
            keepAlive(io, s, r, keep_alive_ms);
            return msg.embeddings;
        }
    }
}

/// Stop the running request (it returns what it has so far).
pub fn cancel(io: std.Io) void {
    const s = &chat_slot;
    if (!s.busy.load(.acquire)) return;
    s.stdin_mutex.lockUncancelable(io);
    defer s.stdin_mutex.unlock(io);
    sendCancel(s);
}

pub fn cancelScoped(io: std.Io, generation: *std.atomic.Value(u64)) void {
    _ = generation.fetchAdd(1, .acq_rel);
    const s = &chat_slot;
    s.stdin_mutex.lockUncancelable(io);
    defer s.stdin_mutex.unlock(io);
    const active = s.active_cancellation orelse return;
    if (active.generation == generation and active.cancelled()) sendCancel(s);
}

fn sendCancel(s: *Slot) void {
    const w = s.stdin_writer orelse return;
    w.interface.writeAll("{\"cmd\":\"cancel\"}\n") catch return;
    w.interface.flush() catch {};
}

/// Stop both runners (frees the models' memory).
pub fn unload(io: std.Io) void {
    unloadChat(io);
    unloadEmbeddings(io);
}

/// Stop the chat runner and let the worker release its pipes and buffers.
pub fn unloadChat(io: std.Io) void {
    unloadSlot(io, &chat_slot);
}

pub fn unloadEmbeddings(io: std.Io) void {
    unloadSlot(io, &embed_slot);
}

fn unloadSlot(io: std.Io, slot: *Slot) void {
    while (!slot.mutex.tryLock()) {
        slot.stop_mutex.lockUncancelable(io);
        if (slot.stop_handle) |handle| handle.stop();
        slot.stop_mutex.unlock(io);
        io.sleep(.fromMilliseconds(50), .awake) catch return;
    }
    defer slot.mutex.unlock(io);
    stop(io, slot);
}

/// The chat model is loaded right now.
pub fn loaded() bool {
    return chat_slot.is_loaded.load(.acquire);
}

/// The chat or embedding model is answering a request right now.
pub fn busyNow() bool {
    return chat_slot.busy.load(.acquire) or embed_slot.busy.load(.acquire);
}

/// The embedding model is loaded right now.
fn embeddingsLoaded() bool {
    return embed_slot.is_loaded.load(.acquire);
}

/// The runner died or the pipe broke: stop it and explain.
fn lost(io: std.Io, s: *Slot, arena: std.mem.Allocator, diag: *[]const u8) Error {
    stop(io, s);
    const why = tail(io, s, arena);
    diag.* = std.fmt.allocPrint(arena, "GhostPen's {s} stopped (crash or out of memory){s}{s}", .{ s.name, if (why.len > 0) ": " else ".", why }) catch "GhostPen's built-in model stopped.";
    return error.LocalFailed;
}

fn tail(io: std.Io, s: *Slot, arena: std.mem.Allocator) []const u8 {
    s.stderr_tail.mutex.lockUncancelable(io);
    defer s.stderr_tail.mutex.unlock(io);
    const t = std.mem.trim(u8, s.stderr_tail.buffer[0..s.stderr_tail.len], " \t\r\n");
    return arena.dupe(u8, diagnostics.diagnosticLine(t)) catch "";
}

/// The slot's runner for `cfg`, started (and the model loaded) if needed.
/// Caller holds `s.mutex`.
fn ensure(io: std.Io, s: *Slot, gpa: std.mem.Allocator, arena: std.mem.Allocator, cfg: Config, diag: *[]const u8) Error!*Runner {
    const key = try keyOf(arena, cfg);
    if (s.runner) |r| {
        if (std.mem.eql(u8, r.key, key) and serves(r, cfg)) {
            r.idle_minutes = cfg.idle_minutes;
            return r;
        }
        if (std.mem.eql(u8, r.key, key)) log.info("restarting the {s} for a {d}-token context", .{ s.name, cfg.ctx });
        stop(io, s);
    }
    const file = if (cfg.model.len > 0) cfg.model else cfg.embed_model orelse "";
    std.Io.Dir.cwd().access(io, file, .{}) catch {
        diag.* = std.fmt.allocPrint(arena, "The model file is missing: {s}. Download it in Settings → Built-in models.", .{file}) catch "The model file is missing.";
        return error.LocalFailed;
    };
    return start(io, s, gpa, arena, .{ .cfg = cfg, .key = key, .diag = diag }) catch |err| {
        // The GPU ran out of memory mid-load (llama.cpp aborts then). Two
        // strikes before the CPU: the first failure is often the previous
        // runner's VRAM not released yet (a kill returns before the driver
        // frees), so wait a moment and try the same plan once more.
        switch (err) {
            error.GpuFailed => {},
            error.LocalFailed => return error.LocalFailed,
            error.OutOfMemory => return error.OutOfMemory,
        }
        log.warn("GPU load failed ({s}); retrying after the previous runner's memory release", .{diag.*});
        std.Io.sleep(io, .fromSeconds(3), .awake) catch {};
        if (start(io, s, gpa, arena, .{ .cfg = cfg, .key = key, .diag = diag })) |r| return r else |again| switch (again) {
            error.GpuFailed => {},
            error.LocalFailed => return error.LocalFailed,
            error.OutOfMemory => return error.OutOfMemory,
        }
        log.warn("GPU load failed again ({s}); loading on the CPU", .{diag.*});
        var cpu = cfg;
        cpu.gpu = false;
        return start(io, s, gpa, arena, .{ .cfg = cpu, .key = key, .diag = diag }) catch |e| switch (e) {
            error.GpuFailed => error.LocalFailed,
            else => |x| x,
        };
    };
}

/// Start the helper for `cfg` and wait until its model is loaded.
const StartOptions = struct {
    cfg: Config,
    key: []const u8,
    diag: *[]const u8,
};

fn start(io: std.Io, s: *Slot, gpa: std.mem.Allocator, arena: std.mem.Allocator, options: StartOptions) (Error || error{GpuFailed})!*Runner {
    const cfg = options.cfg;
    const key = options.key;
    const diag = options.diag;
    const argv = try runnerArgs(arena, cfg);
    var child = runner_process.spawn(io, argv) catch |err| {
        diag.* = std.fmt.allocPrint(arena, "Could not start GhostPen's built-in model runner ({s}).", .{@errorName(err)}) catch "Could not start GhostPen's built-in model runner.";
        return error.LocalFailed;
    };

    const storage = try runner_process.allocate(Runner, io, gpa, &child, 16 * 1024 * 1024);
    const r = storage.runner;
    const buf = storage.buffer;
    const owned_key = gpa.dupe(u8, key) catch {
        gpa.free(buf);
        gpa.destroy(r);
        child.deinit(io);
        return error.OutOfMemory;
    };
    r.* = .{
        .child = child,
        .key = owned_key,
        .stdout_buf = buf,
        .reader = undefined,
        .stdin = undefined,
        .gpu = &.{},
        .ctx = 0,
        .last_used = .now(io, .awake),
        .idle_minutes = cfg.idle_minutes,
        .requested_ctx = cfg.ctx,
    };
    r.reader = r.child.child.stdout.?.readerStreaming(io, r.stdout_buf);
    r.stdin = r.child.child.stdin.?.writerStreaming(io, &r.stdin_buf);
    gpa_global = gpa;
    s.stderr_tail.clear(io);
    s.runner = r;
    s.stop_mutex.lockUncancelable(io);
    s.stop_handle = r.child.stop_handle;
    s.stop_mutex.unlock(io);
    r.stderr_thread = std.Thread.spawn(.{}, diagnostics.Tail.drain, .{ &s.stderr_tail, io, r.child.child.stderr.?, &logRunnerStderr }) catch {
        // Nothing would drain stderr: the helper could block on it.
        stop(io, s);
        diag.* = "Could not start GhostPen's built-in model runner (no thread).";
        return error.LocalFailed;
    };
    {
        s.stdin_mutex.lockUncancelable(io);
        defer s.stdin_mutex.unlock(io);
        s.stdin_writer = &r.stdin;
    }

    const ready = try readReady(io, s, arena, r, cfg.gpu, diag);
    r.ctx = ready.ctx;
    r.gpu = gpa.dupe(u8, ready.gpu orelse "CPU") catch &.{};
    s.is_loaded.store(true, .release);
    if (cfg.model.len > 0) metrics.modelLoaded(io, std.fs.path.basename(cfg.model), r.gpu, r.ctx, ready.load_ms);
    if (cfg.model.len > 0)
        log.info("built-in model loaded: {s} ({d}-token context, {s})", .{ std.fs.path.basename(cfg.model), r.ctx, if (r.gpu.len > 0) r.gpu else "CPU" })
    else
        log.info("embedding model loaded: {s} ({s})", .{ std.fs.path.basename(cfg.embed_model orelse ""), if (r.gpu.len > 0) r.gpu else "CPU" });

    if (watchdog == null) watchdog = std.Thread.spawn(.{}, idleWatch, .{io}) catch null;
    return r;
}

fn runnerArgs(arena: std.mem.Allocator, cfg: Config) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ cfg.exe, "--llm-helper", "--ctx", try std.fmt.allocPrint(arena, "{d}", .{cfg.ctx}) });
    if (cfg.model.len > 0) try argv.appendSlice(arena, &.{ "--model", cfg.model });
    if (cfg.mmproj) |m| try argv.appendSlice(arena, &.{ "--mmproj", m });
    if (cfg.embed_model) |m| try argv.appendSlice(arena, &.{ "--embed-model", m });
    try argv.appendSlice(arena, &.{ "--kv-type", cfg.kv_type, "--flash-attn", cfg.flash_attn });
    if (cfg.min_ctx > 0) try argv.appendSlice(arena, &.{ "--min-ctx", try std.fmt.allocPrint(arena, "{d}", .{cfg.min_ctx}) });
    if (!cfg.gpu) try argv.append(arena, "--cpu");
    if (cfg.moe_pct > 0) try argv.appendSlice(arena, &.{ "--moe-pct", try std.fmt.allocPrint(arena, "{d}", .{cfg.moe_pct}) });
    return argv.items;
}

const RunnerReady = struct { ready: bool = false, ctx: u32 = 0, gpu: ?[]const u8 = null, load_ms: u64 = 0 };

fn readReady(io: std.Io, s: *Slot, arena: std.mem.Allocator, r: *Runner, use_gpu: bool, diag: *[]const u8) (Error || error{GpuFailed})!RunnerReady {
    // Wait for the ready line (the model loads in the helper); anything else
    // a GPU backend prints on stdout first is skipped.
    var deadline: Deadline = .{ .child = &r.child, .kill_after_ms = load_timeout_ms };
    deadline.start(io);
    const ready: RunnerReady = while (true) {
        const line = (r.reader.interface.takeDelimiter('\n') catch null) orelse {
            deadline.finish();
            stop(io, s);
            const why = tail(io, s, arena);
            diag.* = if (deadline.timed_out.load(.acquire))
                "The built-in model took more than 10 minutes to load and was stopped."
            else
                std.fmt.allocPrint(arena, "The built-in model could not be loaded{s}{s}", .{ if (why.len > 0) ": " else ".", why }) catch "The built-in model could not be loaded.";
            const gpu_error = diagnostics.gpuLoadError(why);
            if (use_gpu and gpu_error and !deadline.timed_out.load(.acquire)) return error.GpuFailed;
            return error.LocalFailed;
        };
        const parsed = std.json.parseFromSliceLeaky(RunnerReady, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (parsed.ready) break parsed;
    };
    deadline.finish();
    return ready;
}

/// Kill the slot's runner and free it. The caller holds its mutex.
fn stop(io: std.Io, s: *Slot) void {
    const r = s.runner orelse return;
    {
        s.stdin_mutex.lockUncancelable(io);
        defer s.stdin_mutex.unlock(io);
        s.stdin_writer = null;
    }
    s.runner = null;
    s.stop_mutex.lockUncancelable(io);
    s.stop_handle = null;
    s.stop_mutex.unlock(io);
    s.is_loaded.store(false, .release);
    // Kill, let the stderr drain see EOF and end, then reap (which closes
    // the pipes): never close a pipe another thread still reads.
    r.child.stop();
    if (r.stderr_thread) |t| t.join();
    r.child.deinit(io);
    gpa_global.free(r.key);
    gpa_global.free(r.stdout_buf);
    if (r.gpu.len > 0) gpa_global.free(r.gpu);
    gpa_global.destroy(r);
    log.info("{s} unloaded", .{s.name});
}

fn logRunnerStderr(line: []const u8) void {
    // Errors and load notes (GPU split, expert offload).
    log.info("runner: {s}", .{line});
}

/// Stop each runner once it's been idle long enough: its request's
/// keep_alive, else `idle_minutes` (0: never). Never while a request runs.
fn idleWatch(io: std.Io) void {
    while (true) {
        io.sleep(.fromSeconds(5), .awake) catch return;
        for ([_]*Slot{ &chat_slot, &embed_slot }) |s| {
            if (s.busy.load(.acquire)) continue;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            const r = s.runner orelse continue;
            const limit_ms: i64 = if (r.idle_override_ms) |ms| std.math.cast(i64, ms) orelse std.math.maxInt(i64) else if (r.idle_minutes == 0) continue else @as(i64, r.idle_minutes) * 60_000;
            const idle = r.last_used.durationTo(.now(io, .awake));
            if (idle.raw.toMilliseconds() >= limit_ms) stop(io, s);
        }
    }
}

test keyOf {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = try keyOf(arena.allocator(), .{ .exe = "x", .model = "m", .ctx = 8192 });
    const b = try keyOf(arena.allocator(), .{ .exe = "x", .model = "m", .ctx = 4096 });
    const c = try keyOf(arena.allocator(), .{ .exe = "x", .model = "n", .ctx = 8192 });
    // The context size is compared apart (at least as much is fine).
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(!std.mem.eql(u8, a, c));
}
