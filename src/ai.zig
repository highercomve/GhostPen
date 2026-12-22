//! OpenAI-compatible `/chat/completions` client: one code path for Ollama,
//! LM Studio, OpenAI, OpenRouter, Groq and any compatible endpoint.
//!
//! Ported from GhostPen's ai.rs: the same prompts (verbatim), SSE streaming,
//! vision input for OCR, `GET /models`, and bounded requests with readable
//! errors. Editing actions keep thinking off; the Summary reader can request
//! it explicitly and receive it separately from the answer.

const http_timeout = @import("http_timeout.zig");
const std = @import("std");
const settings = @import("settings.zig");
const local_llm = @import("local_llm.zig");
const chat_format = @import("chat_format.zig");
pub const channels = @import("ai_stream.zig");
pub const telemetry = @import("ai_observer.zig");

pub const Profile = settings.Profile;

/// Resolves a "Built-in" profile to the runner's configuration (model
/// file, context, GPU); set by the app and the CLI. Null: no built-in models.
pub var local_resolver: ?*const fn (arena: std.mem.Allocator, profile: Profile, diag: *Diag) Error!local_llm.Config = null;

/// The device's own model ("system" profiles: Gemini Nano on Android), set
/// by the app where it exists. `on_text` gets the reply as it grows (null:
/// not streamed); `png`, an image for it to read. Null: no system model.
pub var system_generate: ?*const fn (arena: std.mem.Allocator, req: SystemRequest, sink: ?TextSink, diag: *Diag) Error![]const u8 = null;

pub const SystemRequest = struct {
    system: []const u8,
    prompt: []const u8,
    png: ?[]const u8 = null,
    temperature: f64,
    max_tokens: u32,
};

/// Where a streamed reply's pieces go (type-erased: the callers' are generic).
pub const TextSink = struct {
    ctx: *anyopaque,
    on_text: *const fn (ctx: *anyopaque, text: []const u8) void,
};

fn systemCompletion(arena: std.mem.Allocator, req: Request, sink: ?TextSink, diag: *Diag) Error![]const u8 {
    const generate = system_generate orelse return fail(diag, "This device has no on-device model GhostPen can use.");
    const text, const image: ?[]const u8 = switch (req.user) {
        .text => |t| .{ t, null },
        .image_with_text => |iw| .{ iw.text, iw.png },
    };
    const out = try generate(arena, .{
        .system = req.system,
        .prompt = text,
        .png = image,
        .temperature = req.profile.temperature,
        .max_tokens = max_tokens,
    }, sink, diag);
    return stripReasoning(arena, out);
}

/// Total time for one request (the Tauri app's reqwest timeout).
pub const request_timeout_ms: u32 = 60_000;
pub const max_tokens = 2048;
/// The most an endpoint's answer may hold (a streamed one included), and
/// one SSE line: far past any real answer, short of a runaway one.
const max_response_bytes = 16 * 1024 * 1024;
const max_sse_line_bytes = 1024 * 1024;
const too_large = "The endpoint's answer is too large.";

pub const Level = enum { subtle, balanced, strong };

/// Why a request failed, for the UI. Points into the arena passed to the call.
pub const Diag = struct { message: []const u8 = "" };

pub const Error = error{ AiFailed, OutOfMemory };

// ---- prompts ---------------------------------------------------------------------------

/// Every action but Translate answers in the text's own language: without
/// this, small models proofread or rewrite Spanish into English.
const keep_language = " Write the result in the same language as the text; never translate it.";

/// The system prompt of a built-in action, or null for an unknown id.
pub fn builtinPrompt(arena: std.mem.Allocator, action: []const u8, lang: ?[]const u8, level: Level) !?[]const u8 {
    const base = (try builtinBase(arena, action, lang, level)) orelse return null;
    if (std.mem.eql(u8, action, "translate")) return base;
    return try std.mem.concat(arena, u8, &.{ base, keep_language });
}

fn builtinBase(arena: std.mem.Allocator, action: []const u8, lang: ?[]const u8, level: Level) !?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, action, "proofread"))
        return "Fix all spelling, grammar, syntax, and punctuation errors. Maintain the original tone. Return ONLY the finalized text. No conversational filler, notes, or wrapper quotes.";
    if (eq(u8, action, "professional")) return switch (level) {
        .subtle => "Lightly adjust the text to sound a bit more professional and polished, staying close to the original wording and length. Return ONLY the rewritten text, with no explanations.",
        .strong => "Rewrite the text into a highly formal, polished, corporate-professional tone. Return ONLY the rewritten text, with no explanations.",
        .balanced => "Rewrite the text to be professional, polite, and clear. Return ONLY the rewritten text, with no explanations.",
    };
    if (eq(u8, action, "casual")) return switch (level) {
        .subtle => "Lightly relax the tone to be a bit more casual and friendly, keeping it close to the original. Return ONLY the rewritten text, with no explanations.",
        .strong => "Rewrite the text in a very casual, relaxed, informal tone \u{2014} like chatting with a close friend. Return ONLY the rewritten text, with no explanations.",
        .balanced => "Rewrite the text in a casual, friendly, conversational tone. Keep it natural and approachable. Return ONLY the rewritten text, with no explanations.",
    };
    if (eq(u8, action, "concise")) return switch (level) {
        .subtle => "Tighten the text slightly, trimming obvious redundancy while keeping nearly all detail. Return ONLY the condensed text.",
        .strong => "Aggressively condense the text to the absolute minimum needed to convey the essential point. Return ONLY the condensed text.",
        .balanced => "Condense the text to be short and precise while preserving all core information. Return ONLY the condensed text.",
    };
    if (eq(u8, action, "expand")) return switch (level) {
        .subtle => "Expand the text slightly with a little more detail and clarity, keeping it close to the original length. Return ONLY the expanded text, with no explanations or filler.",
        .strong => "Substantially expand the text with rich detail, examples, and elaboration, significantly increasing its length while preserving meaning and tone. Return ONLY the expanded text, with no explanations or filler.",
        .balanced => "Expand the text with more detail, elaboration, and supporting context while preserving its original meaning and tone. Return ONLY the expanded text, with no explanations or filler.",
    };
    if (eq(u8, action, "translate"))
        return try std.fmt.allocPrint(arena, "Auto-detect the source language. Translate the text into natural, fluent {s}, preserving formatting and tone. Translate all of it, including any notes that are part of the text. Return ONLY the translated text \u{2014} never add notes, comments, explanations, or quotes of your own.", .{lang orelse "English"});
    return null;
}

/// The prompt-bar instruction wrapped as a system prompt (`"` becomes `'`).
pub fn instructionPrompt(arena: std.mem.Allocator, instruction: []const u8) ![]const u8 {
    const safe = try arena.dupe(u8, instruction);
    std.mem.replaceScalar(u8, safe, '"', '\'');
    return std.fmt.allocPrint(arena, "You are a precise text editor. Apply the following instruction to the user's text: \"{s}\". Keep the text's own language unless the instruction asks for another. Return ONLY the resulting text \u{2014} no explanations, notes, preamble, or wrapper quotes.", .{safe});
}

pub const ocr_system_prompt = "Extract all visible text from the image. Preserve line breaks and paragraph structure as closely as possible. Return ONLY the extracted text, with no markdown, no explanations, and no wrapper quotes.";
pub const ocr_user_text = "Extract all text from this image.";

// ---- requests --------------------------------------------------------------------------

/// The user message: plain text, or text plus a PNG image (vision models).
pub const UserContent = union(enum) {
    text: []const u8,
    image_with_text: struct { text: []const u8, png: []const u8 },
};

pub const Request = struct {
    cancellation: ?local_llm.Cancellation = null,
    profile: Profile,
    system: []const u8,
    user: UserContent,
    observer: ?telemetry.Observer = null,
    report_endpoint_body: bool = true,
};
const EndpointUsage = struct { prompt_tokens: ?u64 = null, completion_tokens: ?u64 = null };

/// The request body (`thinking` toggles the backend's reasoning phase, both
/// spellings: llama.cpp/vLLM `chat_template_kwargs.enable_thinking`, Ollama `think`).
fn buildBody(arena: std.mem.Allocator, req: Request, thinking: bool, stream: bool) error{OutOfMemory}![]const u8 {
    // An Allocating writer only fails when allocation does.
    return writeBody(arena, req, thinking, stream) catch error.OutOfMemory;
}

fn writeBody(arena: std.mem.Allocator, req: Request, thinking: bool, stream: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(req.profile.model);
    try jw.objectField("messages");
    try jw.beginArray();
    try jw.write(.{ .role = "system", .content = req.system });
    try jw.beginObject();
    try jw.objectField("role");
    try jw.write("user");
    try jw.objectField("content");
    switch (req.user) {
        .text => |t| try jw.write(t),
        .image_with_text => |iw| {
            const b64 = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(iw.png.len));
            _ = std.base64.standard.Encoder.encode(b64, iw.png);
            const url = try std.fmt.allocPrint(arena, "data:image/png;base64,{s}", .{b64});
            try jw.write(.{
                .{ .type = "text", .text = iw.text },
                .{ .type = "image_url", .image_url = .{ .url = url } },
            });
        },
    }
    try jw.endObject();
    try jw.endArray();
    try jw.objectField("temperature");
    try jw.write(req.profile.temperature);
    try jw.objectField("max_tokens");
    try jw.write(max_tokens);
    try jw.objectField("chat_template_kwargs");
    try jw.write(.{ .enable_thinking = thinking });
    try jw.objectField("think");
    try jw.write(thinking);
    try jw.objectField("stream");
    try jw.write(stream);
    try jw.endObject();
    return out.written();
}

fn endpoint(arena: std.mem.Allocator, base_url: []const u8, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimEnd(u8, base_url, "/"), path });
}

/// One HTTP exchange, bounded by `request_timeout_ms`. The response body is
/// written to `sink`; the status is returned. Network failures set `diag`.
const ExchangeOptions = struct {
    cancellation: ?local_llm.Cancellation = null,
    method: std.http.Method,
    url: []const u8,
    api_key: []const u8,
    body: ?[]const u8,
};

fn exchange(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    options: ExchangeOptions,
    sink: *std.Io.Writer,
    diag: *Diag,
) Error!std.http.Status {
    const method = options.method;
    const url = options.url;
    const api_key = options.api_key;
    const body = options.body;
    const auth: ?[]const u8 = if (api_key.len > 0) try std.fmt.allocPrint(arena, "Bearer {s}", .{api_key}) else null;

    const Fetch = struct {
        fn run(i: std.Io, alloc: std.mem.Allocator, m: std.http.Method, u: []const u8, a: ?[]const u8, b: ?[]const u8, w: *std.Io.Writer) anyerror!std.http.Status {
            var client: std.http.Client = .{ .allocator = alloc, .io = i };
            defer client.deinit();
            const res = try client.fetch(.{
                .location = .{ .url = u },
                .method = m,
                .payload = b,
                .keep_alive = false,
                .headers = .{
                    .accept_encoding = .{ .override = "identity" },
                    .content_type = if (b != null) .{ .override = "application/json" } else .default,
                    .authorization = if (a) |v| .{ .override = v } else .default,
                },
                .response_writer = w,
            });
            // fetch never flushes the writer: a body shorter than its buffer
            // (a short non-streamed answer) would never reach the sink.
            try w.flush();
            return res.status;
        }
    };
    const Outcome = union(enum) { done: anyerror!std.http.Status, timeout: bool };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);
    sel.concurrent(.done, Fetch.run, .{ io, gpa, method, url, auth, body, sink }) catch return fail(diag, "Could not start the request.");
    // The fetch points into this frame: never return while it may still run.
    sel.concurrent(.timeout, http_timeout.Wait(local_llm.Cancellation, local_llm.Cancellation.cancelled).run, .{ io, request_timeout_ms, options.cancellation }) catch {
        sel.cancelDiscard();
        return fail(diag, "Could not start the request.");
    };
    const first = sel.await() catch {
        sel.cancelDiscard();
        return fail(diag, "Request cancelled.");
    };
    sel.cancelDiscard();
    return switch (first) {
        .timeout => |cancelled| if (cancelled) fail(diag, "Request cancelled.") else fail(diag, "Request timed out \u{2014} is the endpoint reachable?"),
        .done => |r| r catch |err| switch (err) {
            error.ConnectionRefused, error.UnknownHostName, error.NetworkUnreachable, error.HostUnreachable, error.ConnectionResetByPeer, error.ConnectionTimedOut => fail(diag, "Could not connect to the endpoint."),
            error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidFormat, error.UnexpectedCharacter, error.InvalidPort => fail(diag, "The endpoint URL is not valid."),
            error.OutOfMemory => error.OutOfMemory,
            else => failFmt(arena, diag, "Request failed ({s}).", .{@errorName(err)}),
        },
    };
}

fn fail(diag: *Diag, message: []const u8) error{AiFailed} {
    diag.message = message;
    return error.AiFailed;
}

fn failFmt(arena: std.mem.Allocator, diag: *Diag, comptime fmt: []const u8, args: anytype) Error {
    diag.message = std.fmt.allocPrint(arena, fmt, args) catch return error.OutOfMemory;
    return error.AiFailed;
}

/// "API 404 Not Found: <first 200 chars of the body>".
fn apiError(arena: std.mem.Allocator, diag: *Diag, status: std.http.Status, body: []const u8) Error {
    const text = truncate(std.mem.trim(u8, body, " \t\r\n"), 200);
    const phrase = status.phrase() orelse "";
    if (text.len == 0) return failFmt(arena, diag, "API returned {d} {s}", .{ @intFromEnum(status), phrase });
    return failFmt(arena, diag, "API {d} {s}: {s}{s}", .{ @intFromEnum(status), phrase, text, if (text.len < std.mem.trim(u8, body, " \t\r\n").len) "\u{2026}" else "" });
}

const truncate = @import("text.zig").truncate;

fn exchangeCompletion(resources: local_llm.Resources, req: Request, body: []const u8, writer: *std.Io.Writer, diag: *Diag) Error!std.http.Status {
    const url = try endpoint(resources.arena, req.profile.baseUrl, "/chat/completions");
    return exchange(resources.io, resources.gpa, resources.arena, .{ .method = .POST, .url = url, .api_key = req.profile.apiKey, .body = body, .cancellation = req.cancellation }, writer, diag);
}

fn reportEndpointUsage(req: Request, usage_result: ?EndpointUsage) void {
    if (req.observer) |o| o.emit(.{ .stage = .complete, .stats = .{
        .model = req.profile.model,
        .backend = req.profile.name,
        .requests = 1,
        .promptTokens = if (usage_result) |usage| usage.prompt_tokens else null,
        .generatedTokens = if (usage_result) |usage| usage.completion_tokens else null,
    } });
}

/// One non-streamed completion; the reasoning blocks are stripped.
fn postCompletion(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, req: Request, thinking: bool, diag: *Diag) Error![]const u8 {
    if (req.observer) |o| o.emit(.{ .stage = .waiting, .stats = .{ .model = req.profile.model, .backend = req.profile.name } });
    const body = try buildBody(arena, req, thinking, false);
    var out: Capped = .{ .arena = arena };
    out.init();
    const status = exchangeCompletion(.{ .io = io, .gpa = gpa, .arena = arena }, req, body, &out.writer, diag) catch |err|
        return out.failure(err, diag);
    if (status.class() != .success) return apiError(arena, diag, status, if (req.report_endpoint_body) out.list.items else "");
    const Resp = struct { usage: ?EndpointUsage = null, choices: []const struct { message: struct { content: ?[]const u8 = null } } };
    const parsed = std.json.parseFromSliceLeaky(Resp, arena, out.list.items, .{ .ignore_unknown_fields = true }) catch
        return failFmt(arena, diag, "Parse error: unexpected response from the endpoint", .{});
    const content = if (parsed.choices.len > 0) parsed.choices[0].message.content orelse "" else "";
    reportEndpointUsage(req, parsed.usage);
    return stripReasoning(arena, content);
}

/// One completion on GhostPen's built-in model; `on_chunk` gets the visible deltas.
fn localCompletion(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, options: ChannelOptions, ctx: anytype, comptime on_chunk: fn (@TypeOf(ctx), []const u8) void) Error![]const u8 {
    const res = try runLocal(false, .{ .io = io, .gpa = gpa, .arena = arena }, options, ctx, on_chunk);
    return stripReasoning(arena, res.text);
}

fn runLocal(
    comptime split_channels: bool,
    resources: local_llm.Resources,
    options: ChannelOptions,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), if (split_channels) channels.Delta else []const u8) void,
) Error!local_llm.Result {
    const req = options.req;
    const diag = options.diag;
    const text, const image: ?[]const u8 = switch (req.user) {
        .text => |t| .{ t, null },
        .image_with_text => |iw| .{ iw.text, iw.png },
    };
    const resolver = local_resolver orelse return fail(diag, "Built-in models aren't available in this build.");
    const cfg = try resolver(resources.arena, req.profile, diag);
    var message: []const u8 = "";
    const chat = if (split_channels) local_llm.chatChannels else local_llm.chat;
    const res = chat(resources.io, resources.gpa, resources.arena, .{ .cfg = cfg, .req = .{
        .system = req.system,
        .user = text,
        .temperature = req.profile.temperature,
        .think = options.thinking,
        .max_tokens = max_tokens,
        .image = image,
        .observer = req.observer,
        .cancellation = req.cancellation,
    }, .diag = &message }, ctx, on_chunk) catch |err| switch (err) {
        error.LocalFailed => return fail(diag, message),
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (res.cancelled) return fail(diag, "Cancelled.");
    return res;
}

fn ignoreChunk(_: void, _: []const u8) void {}

/// A non-streamed completion from the profile's endpoint or the built-in model.
fn completion(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, req: Request, thinking: bool, diag: *Diag) Error![]const u8 {
    if (req.profile.isLocal()) return localCompletion(io, gpa, arena, .{ .req = req, .thinking = thinking, .diag = diag }, {}, ignoreChunk);
    if (req.profile.isSystem()) return systemCompletion(arena, req, null, diag);
    return postCompletion(io, gpa, arena, req, thinking, diag);
}

/// One completion, thinking off (never retried with thinking on).
pub fn complete(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, req: Request, diag: *Diag) Error![]const u8 {
    const out = try completion(io, gpa, arena, req, false, diag);
    return checked(out, req, diag);
}

/// An empty answer is an error; one that reads like the model's reasoning
/// is logged and returned rather than classified by prose heuristics.
fn checked(out: []const u8, req: Request, diag: *Diag) Error![]const u8 {
    if (out.len == 0) return fail(diag, "Model returned empty output");
    const input: ?[]const u8 = switch (req.user) {
        .text => |t| t,
        .image_with_text => null,
    };
    if (looksLikeReasoning(out, input)) std.log.warn("the answer reads like the model's reasoning; try another model", .{});
    return out;
}

/// Streaming completion (SSE): `on_chunk(ctx, delta)` for each content delta.
/// Returns the final text (reasoning blocks stripped).
pub const StreamOptions = struct {
    req: Request,
    diag: *Diag,
};

pub fn completeStream(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    options: StreamOptions,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), []const u8) void,
) Error![]const u8 {
    const req = options.req;
    const diag = options.diag;
    const Forward = struct {
        ctx: @TypeOf(ctx),
        observer: ?telemetry.Observer,
        model: []const u8,
        backend: []const u8,
        fn chunk(self: *@This(), delta: channels.Delta) void {
            if (delta.channel == .answer and delta.text.len > 0) if (self.observer) |o| o.emit(.{ .stage = .generating, .stats = .{ .model = self.model, .backend = self.backend } });
            if (delta.channel == .answer) on_chunk(self.ctx, delta.text);
        }
    };
    var forward: Forward = .{ .ctx = ctx, .observer = if (req.profile.isLocal()) null else req.observer, .model = req.profile.model, .backend = req.profile.name };
    return completeStreamChannels(io, gpa, arena, .{ .req = req, .thinking = false, .diag = diag }, &forward, Forward.chunk);
}

/// Explicit exposed channels for readers. Other streaming callers receive
/// only the answer through completeStream's adapter above, with thinking off.
pub const ChannelOptions = struct {
    req: Request,
    thinking: bool,
    diag: *Diag,
};

pub fn completeStreamChannels(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    options: ChannelOptions,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), channels.Delta) void,
) Error![]const u8 {
    const req = options.req;
    const diag = options.diag;
    if (req.profile.isSystem()) {
        const Adapter = struct {
            fn text(c: *anyopaque, t: []const u8) void {
                const inner: @TypeOf(ctx) = @ptrCast(@alignCast(c));
                on_chunk(inner, .{ .channel = .answer, .text = t });
            }
        };
        const sink: ?TextSink = if (@typeInfo(@TypeOf(ctx)) == .pointer) .{ .ctx = @ptrCast(@constCast(ctx)), .on_text = Adapter.text } else null;
        const out = try systemCompletion(arena, req, sink, diag);
        return checked(std.mem.trim(u8, out, " \t\r\n"), req, diag);
    }
    if (req.profile.isLocal()) {
        const res = try runLocal(true, .{ .io = io, .gpa = gpa, .arena = arena }, options, ctx, on_chunk);
        return checked(std.mem.trim(u8, res.text, " \t\r\n"), req, diag);
    }
    const callback_context = ctx;
    return streamEndpoint(io, gpa, arena, options, .bind(&callback_context, on_chunk));
}

fn streamEndpoint(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, options: ChannelOptions, callback: DeltaCallback) Error![]const u8 {
    const req = options.req;
    const thinking = options.thinking;
    const diag = options.diag;
    const body = try buildBody(arena, req, thinking, true);
    if (req.observer) |o| o.emit(.{ .stage = .waiting, .stats = .{ .model = req.profile.model, .backend = req.profile.name } });
    var sink: SseSink = .{ .arena = arena, .callback = callback };
    sink.init();
    const status = exchangeCompletion(.{ .io = io, .gpa = gpa, .arena = arena }, req, body, &sink.writer, diag) catch |err| {
        sink.cancel() catch {};
        if (sink.normalized.failed) return fail(diag, channels.limit_message);
        if (sink.too_large) return fail(diag, too_large);
        if (sink.oom) return error.OutOfMemory;
        return err;
    };
    // Its errors are the flags below (a last line past the cap, or memory).
    sink.finish() catch {};
    if (sink.normalized.failed) return fail(diag, channels.limit_message);
    if (sink.oom) return error.OutOfMemory;
    if (sink.too_large) return fail(diag, too_large);
    if (status.class() != .success) return apiError(arena, diag, status, sink.raw.items);

    reportEndpointUsage(req, sink.usage);

    const out = std.mem.trim(u8, sink.normalized.answer.items, " \t\r\n");
    return checked(out, req, diag);
}

const DeltaCallback = struct {
    context: ?*const anyopaque = null,
    callback: ?*const fn (*const anyopaque, channels.Delta) void = null,

    fn bind(context: anytype, comptime on_chunk: anytype) DeltaCallback {
        const Adapter = struct {
            fn call(ptr: *const anyopaque, delta: channels.Delta) void {
                const value: @TypeOf(context) = @ptrCast(@alignCast(ptr));
                on_chunk(value.*, delta);
            }
        };
        return .{ .context = @ptrCast(context), .callback = Adapter.call };
    }

    fn emit(self: DeltaCallback, delta: channels.Delta) void {
        if (self.callback) |callback| callback(self.context.?, delta);
    }
};

/// A writer that parses `data:` lines of an SSE body as they arrive.
const SseSink = struct {
    const Self = @This();
    arena: std.mem.Allocator,
    callback: DeltaCallback = .{},
    line: std.ArrayList(u8) = .empty,
    normalized: channels.Stream = undefined,
    structured: bool = false,
    /// The start of the body, for error messages.
    raw: std.ArrayList(u8) = .empty,
    done: bool = false,
    usage: ?EndpointUsage = null,
    oom: bool = false,
    /// A line or the whole body went past its cap.
    too_large: bool = false,
    /// Bytes of the body so far.
    fed: usize = 0,
    /// One byte: a reader streaming into the writer needs some buffer
    /// (an empty one fails an assertion), and a larger one would hold
    /// the deltas back until it fills. With one byte, each byte reaches
    /// `drain` as soon as the next one arrives; the last byte of an SSE
    /// event is its blank separator line, so no delta waits.
    buf: [1]u8 = undefined,
    writer: std.Io.Writer = undefined,

    fn init(self: *Self) void {
        self.normalized = channels.Stream.init(self.arena, null);
        self.writer = .{ .buffer = &self.buf, .vtable = &.{ .drain = drain, .flush = flush } };
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *Self = @alignCast(@fieldParentPtr("writer", w));
        self.feed(w.buffered()) catch return error.WriteFailed;
        w.end = 0;
    }

    /// Buffered bytes first, then `data` (the Writer contract).
    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Self = @alignCast(@fieldParentPtr("writer", w));
        return @import("writer_drain.zig").forward(w, data, splat, self, Self.feed);
    }

    fn feed(self: *Self, bytes: []const u8) !void {
        self.fed += bytes.len;
        if (self.fed > max_response_bytes) {
            self.too_large = true;
            return error.TooLarge;
        }
        errdefer |err| if (err == error.OutOfMemory) {
            self.oom = true;
        };
        if (self.raw.items.len < 1024) try self.raw.appendSlice(self.arena, bytes[0..@min(bytes.len, 1024 - self.raw.items.len)]);
        for (bytes) |b| {
            if (b != '\n') {
                if (self.line.items.len >= max_sse_line_bytes) {
                    self.too_large = true;
                    return error.TooLarge;
                }
                try self.line.append(self.arena, b);
                continue;
            }
            try self.handleLine(std.mem.trim(u8, self.line.items, " \t\r"));
            self.line.clearRetainingCapacity();
        }
    }

    /// Everything written so far, including a last line without '\n'.
    fn finish(self: *Self) !void {
        errdefer |err| if (err == error.OutOfMemory) {
            self.oom = true;
        };
        try self.writer.flush();
        if (self.line.items.len > 0) {
            try self.handleLine(std.mem.trim(u8, self.line.items, " \t\r"));
            self.line.clearRetainingCapacity();
        }
        try self.normalized.finish(self.callback, DeltaCallback.emit);
    }

    fn cancel(self: *Self) !void {
        errdefer |err| if (err == error.OutOfMemory) {
            self.oom = true;
        };
        try self.writer.flush();
        try self.normalized.cancel(self.callback, DeltaCallback.emit);
    }

    fn handleLine(self: *Self, line: []const u8) !void {
        if (self.done or !std.mem.startsWith(u8, line, "data:")) return;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (std.mem.eql(u8, data, "[DONE]")) {
            self.done = true;
            return;
        }
        if (data.len == 0) return;
        const Chunk = struct { usage: ?EndpointUsage = null, choices: []const struct { delta: struct {
            content: ?[]const u8 = null,
            reasoning_content: ?[]const u8 = null,
            reasoning: ?[]const u8 = null,
        } = .{} } = &.{} };
        const parsed = std.json.parseFromSliceLeaky(Chunk, self.arena, data, .{ .ignore_unknown_fields = true }) catch return;
        if (parsed.usage) |usage| self.usage = usage;
        if (parsed.choices.len == 0) return;
        const delta = parsed.choices[0].delta;
        if (delta.reasoning_content orelse delta.reasoning) |thought| {
            self.structured = true;
            try self.normalized.field(.{ .channel = .thinking, .text = thought }, self.callback, DeltaCallback.emit);
        }
        if (delta.content) |content| {
            if (self.structured) {
                try self.normalized.field(.{ .channel = .answer, .text = content }, self.callback, DeltaCallback.emit);
            } else {
                try self.normalized.feed(content, self.callback, DeltaCallback.emit);
            }
        }
    }
};

/// A writer collecting a response body into `arena`, failing past
/// `max_response_bytes` (`over` tells that failure from the others).
const Capped = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,
    over: bool = false,
    oom: bool = false,
    buf: [4096]u8 = undefined,
    writer: std.Io.Writer = undefined,

    fn init(self: *Capped) void {
        self.writer = .{ .buffer = &self.buf, .vtable = &.{ .drain = drain } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Capped = @alignCast(@fieldParentPtr("writer", w));
        return @import("writer_drain.zig").forward(w, data, splat, self, Capped.put);
    }

    fn put(self: *Capped, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.list.items.len + bytes.len > max_response_bytes) {
            self.over = true;
            return error.WriteFailed;
        }
        self.list.appendSlice(self.arena, bytes) catch {
            self.oom = true;
            return error.WriteFailed;
        };
    }

    /// The error for a failed exchange that wrote here.
    fn failure(self: *Capped, err: Error, diag: *Diag) Error {
        if (self.over) return fail(diag, too_large);
        if (self.oom) return error.OutOfMemory;
        return err;
    }
};

/// `GET {base}/models`: the model ids, sorted.
pub fn listModels(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, base_url: []const u8, api_key: []const u8, diag: *Diag) Error![]const []const u8 {
    var out: Capped = .{ .arena = arena };
    out.init();
    const status = exchange(io, gpa, arena, .{ .method = .GET, .url = try endpoint(arena, base_url, "/models"), .api_key = api_key, .body = null }, &out.writer, diag) catch |err|
        return out.failure(err, diag);
    if (status.class() != .success) return failFmt(arena, diag, "Models request returned {d} {s}", .{ @intFromEnum(status), status.phrase() orelse "" });
    const Resp = struct { data: []const struct { id: []const u8 } = &.{} };
    const parsed = std.json.parseFromSliceLeaky(Resp, arena, out.list.items, .{ .ignore_unknown_fields = true }) catch
        return fail(diag, "Parse error: unexpected response from the endpoint");
    if (parsed.data.len == 0) return fail(diag, "No models returned by the endpoint");
    const ids = try arena.alloc([]const u8, parsed.data.len);
    for (parsed.data, ids) |m, *id| id.* = m.id;
    std.mem.sort([]const u8, ids, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return ids;
}

// ---- reasoning leaks -------------------------------------------------------------------

/// Remove inline reasoning blocks (`<think>…</think>`, `<reasoning>…</reasoning>`,
/// gemma's `<|channel>thought…<channel|>`). An unterminated opener drops
/// everything after it (the whole answer was reasoning).
pub fn stripReasoning(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(arena, raw);
    for (chat_format.reasoning_blocks) |b| {
        while (std.mem.indexOf(u8, s.items, b.open)) |start| {
            if (std.mem.indexOfPos(u8, s.items, start, b.close)) |close| {
                try s.replaceRange(arena, start, close + b.close.len - start, "");
            } else {
                s.shrinkRetainingCapacity(start);
            }
        }
    }
    return std.mem.trim(u8, s.items, " \t\r\n");
}

/// Does this look like the model's scratchpad rather than the transformed
/// text? Scored on shape (two points trigger the retry); a false positive
/// only costs one extra round-trip.
pub fn looksLikeReasoning(output: []const u8, input: ?[]const u8) bool {
    const meta = [_][]const u8{
        "the user wants",        "the user is asking",     "thinking process",    "**analysis:**",
        "self-correction",       "drafting the",           "**drafting",          "final check against",
        "**final review",        "**translation strategy", "**breakdown",         "**original text:**",
        "original text:",        "analyze the input",      "analyzing the input", "revising the sentences",
        "here is the corrected", "here's the corrected",   "i need to translate", "i should translate",
        "let me translate",
    };
    var score: u8 = 0;
    for (meta) |m| if (containsIgnoreCase(output, m)) {
        score += 2;
        break;
    };

    var arrows: usize = 0;
    var quoted_items: usize = 0;
    var bullets: usize = 0;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |line| {
        if ((std.mem.indexOf(u8, line, "->") != null or std.mem.indexOf(u8, line, "\u{2192}") != null) and std.mem.indexOfScalar(u8, line, '"') != null) arrows += 1;
        const t = std.mem.trimStart(u8, line, " \t");
        const rest = std.mem.trimStart(u8, t, "0123456789");
        if (rest.len < t.len and rest.len > 0 and rest[0] == '.' and std.mem.startsWith(u8, std.mem.trimStart(u8, rest[1..], " \t"), "\"")) quoted_items += 1;
        if (std.mem.startsWith(u8, t, "*   ")) bullets += 1;
    }
    if (arrows >= 2) score += 2;
    if (quoted_items >= 2) score += 1;
    if (bullets >= 3) score += 1;
    if (input) |in| {
        const i = std.unicode.utf8CountCodepoints(in) catch in.len;
        const o = std.unicode.utf8CountCodepoints(output) catch output.len;
        if (i > 0 and o > i * 5 / 2) score += 1;
    }
    return score >= 2;
}

fn containsIgnoreCase(haystack: []const u8, lower_needle: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(haystack, lower_needle) != null;
}

// ---- tests -----------------------------------------------------------------------------

test stripReasoning {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Hello", try stripReasoning(a, "<think>plan</think> Hello "));
    try std.testing.expectEqualStrings("A B", try stripReasoning(a, "A <reasoning>x</reasoning>B"));
    try std.testing.expectEqualStrings("Out", try stripReasoning(a, "Out <think>never closed"));
    try std.testing.expectEqualStrings("", try stripReasoning(a, "<|channel>thought still thinking"));
}

test looksLikeReasoning {
    try std.testing.expect(!looksLikeReasoning("I have completed the item you requested.", "done thx"));
    try std.testing.expect(looksLikeReasoning("The user wants me to translate this.\nHola", "Hello"));
    try std.testing.expect(looksLikeReasoning("\"dont\" -> \"don't\"\n\"teh\" -> \"the\"", "dont teh"));
    try std.testing.expect(!looksLikeReasoning("a -> b", "a"));
}

test "prompts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = (try builtinPrompt(a, "translate", "Spanish", .balanced)).?;
    try std.testing.expect(std.mem.indexOf(u8, t, "fluent Spanish,") != null);
    try std.testing.expect((try builtinPrompt(a, "nope", null, .balanced)) == null);
    const ins = try instructionPrompt(a, "make it \"pop\"");
    try std.testing.expect(std.mem.indexOf(u8, ins, "\"make it 'pop'\"") != null);
}

test buildBody {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |thinking| {
        const body = try buildBody(a, .{
            .profile = settings.default_profile,
            .system = "sys",
            .user = .{ .image_with_text = .{ .text = ocr_user_text, .png = "PNG" } },
        }, thinking, true);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        try std.testing.expectEqualStrings("gemma4:e4b", v.object.get("model").?.string);
        const content = v.object.get("messages").?.array.items[1].object.get("content").?.array.items;
        try std.testing.expectEqualStrings("data:image/png;base64,UE5H", content[1].object.get("image_url").?.object.get("url").?.string);
        try std.testing.expectEqual(thinking, v.object.get("think").?.bool);
        try std.testing.expectEqual(thinking, v.object.get("chat_template_kwargs").?.object.get("enable_thinking").?.bool);
        try std.testing.expectEqual(true, v.object.get("stream").?.bool);
    }
}

test "SSE sink" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Collect = struct {
        n: usize = 0,
        fn chunk(self: *@This(), _: channels.Delta) void {
            self.n += 1;
        }
    };
    var c: Collect = .{};
    const collector = &c;
    var sink: SseSink = .{ .arena = arena.allocator(), .callback = .bind(&collector, Collect.chunk) };
    sink.init();
    try sink.writer.writeAll("data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"con");
    try sink.writer.writeAll("tent\":\"lo\"}}]}\n\ndata: [DONE]\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"X\"}}]}\n");
    try sink.finish();
    try std.testing.expectEqualStrings("Hello", sink.normalized.answer.items);
    try std.testing.expectEqual(@as(usize, 2), c.n);
}

test "SSE sink: streamed from a reader, deltas as they arrive" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Collect = struct {
        n: usize = 0,
        fn chunk(self: *@This(), _: channels.Delta) void {
            self.n += 1;
        }
    };
    var c: Collect = .{};
    const collector = &c;
    var sink: SseSink = .{ .arena = arena.allocator(), .callback = .bind(&collector, Collect.chunk) };
    sink.init();
    // As the HTTP client does it (this asserted with an empty buffer).
    var r: std.Io.Reader = .fixed("data: {\"choices\":[{\"delta\":{\"content\":\"A\"}}]}\n\n");
    _ = try r.streamRemaining(&sink.writer);
    // The delta is out before any flush (its line ended; only the blank line waits).
    try std.testing.expectEqual(@as(usize, 1), c.n);
    try sink.finish();
    try std.testing.expectEqualStrings("A", sink.normalized.answer.items);
}

test "SSE sink and response collector refuse oversized answers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var sink: SseSink = .{ .arena = arena.allocator() };
    sink.init();
    const chunk = try arena.allocator().alloc(u8, 64 * 1024);
    @memset(chunk, 'x');
    const lines = max_sse_line_bytes / chunk.len + 1;
    const wrote: anyerror!void = for (0..lines) |_| {
        sink.writer.writeAll(chunk) catch |err| break err;
    };
    try std.testing.expectError(error.WriteFailed, wrote);
    try std.testing.expect(sink.too_large);
    try std.testing.expect(!sink.oom);

    var out: Capped = .{ .arena = arena.allocator() };
    out.init();
    const total: anyerror!void = for (0..max_response_bytes / chunk.len + 1) |_| {
        out.writer.writeAll(chunk) catch |err| break err;
    };
    try std.testing.expectError(error.WriteFailed, total);
    try std.testing.expect(out.over);
    var diag: Diag = .{};
    try std.testing.expectEqual(error.AiFailed, out.failure(error.AiFailed, &diag));
    try std.testing.expectEqualStrings(too_large, diag.message);
}

test "SSE exposes structured reasoning and content, with literal answer tokens intact" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Collect = struct {
        arena: std.mem.Allocator,
        answer: std.ArrayList(u8) = .empty,
        thinking: std.ArrayList(u8) = .empty,
        fn chunk(self: *@This(), delta: channels.Delta) void {
            const out = if (delta.channel == .answer) &self.answer else &self.thinking;
            out.appendSlice(self.arena, delta.text) catch unreachable;
        }
    };
    const fixture =
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Analyze the request. \"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning\":\"Private reasoning\",\"content\":\"## Thinking Process:\\n\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"Literal <think> and <channel|> tokens.\"}}]}\n\n" ++
        "data: [DONE]\n\n";
    for (0..fixture.len + 1) |split| {
        var c: Collect = .{ .arena = arena.allocator() };
        const collector = &c;
        var sink: SseSink = .{ .arena = arena.allocator(), .callback = .bind(&collector, Collect.chunk) };
        sink.init();
        try sink.feed(fixture[0..split]);
        try sink.feed(fixture[split..]);
        try sink.finish();
        try std.testing.expectEqualStrings("Analyze the request. Private reasoning", c.thinking.items);
        try std.testing.expectEqualStrings("## Thinking Process:\nLiteral <think> and <channel|> tokens.", c.answer.items);
        try std.testing.expectEqualStrings(c.answer.items, sink.normalized.answer.items);
        try std.testing.expectEqualStrings(c.thinking.items, sink.normalized.thinking.items);
    }
}

test "SSE inline blocks are hidden before completion and output overflow stops delivery" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var sink: SseSink = .{ .arena = arena.allocator() };
    sink.init();
    for ([_][]const u8{ "<thi", "nk>Analyze the request.", " Private reasoning", "</thi" }) |part| {
        const line = try std.fmt.allocPrint(arena.allocator(), "data: {{\"choices\":[{{\"delta\":{{\"content\":{f}}}}}]}}\n\n", .{std.json.fmt(part, .{})});
        try sink.feed(line);
        try std.testing.expectEqualStrings("", sink.normalized.answer.items);
    }
    // Cancellation must leave both snapshots and the displayed stream safe.
    try sink.cancel();
    try std.testing.expectEqualStrings("", sink.normalized.answer.items);
    sink.normalized.limit = sink.normalized.received;
    try std.testing.expectError(error.TooLarge, sink.feed("data: {\"choices\":[{\"delta\":{\"content\":\"more\"}}]}\n\n"));
    try std.testing.expect(sink.normalized.failed);
    try std.testing.expectEqualStrings("", sink.normalized.answer.items);
}
