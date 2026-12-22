//! JSON lines and cancellation shared by the runner threads.
const std = @import("std");

pub const Request = struct {
    id: u64 = 0,
    cmd: []const u8,
    system: []const u8 = "",
    user: []const u8 = "",
    max_tokens: u32 = 2048,
    temperature: f32 = 0.2,
    /// A `request`'s sampler past the temperature (local_llm's `Sampling`).
    sampling: struct {
        top_p: f32 = 0.95,
        top_k: i32 = 40,
        min_p: f32 = 0.05,
        presence_penalty: f32 = 0,
        frequency_penalty: f32 = 0,
        repeat_penalty: f32 = 1,
    } = .{},
    think: bool = false,
    channels: bool = false,
    seed: u32 = 42,
    /// Base64 image (PNG, JPEG, ...), for models with a vision projector.
    image: []const u8 = "",
    /// A JSON Schema the answer must match ("" = free text).
    schema: []const u8 = "",
    /// `embed`: the texts to embed.
    texts: []const []const u8 = &.{},
    /// `embed`: refuse a text longer than the model's context (an error
    /// naming it) instead of embedding only its start.
    reject_overflow: bool = false,
    /// An OpenAI chat request for the model's own template, in place of
    /// `system`/`user` (see the top).
    request: []const u8 = "",
};

/// Request lines: text, or an image in base64 (a 1024-pixel PNG is ~1-3 MB).
pub const max_line_bytes = 32 * 1024 * 1024;

pub var io: std.Io = undefined;
var out_mutex: std.Io.Mutex = .init;
var out_buf: [16 * 1024]u8 = undefined;
var out_writer: std.Io.File.Writer = undefined;
pub var cancel: std.atomic.Value(bool) = .init(false);
/// A request is running. Cleared just before its last line goes out, so
/// the client's next request (sent as soon as it reads that line) is never
/// refused as "busy".
pub var busy: std.atomic.Value(bool) = .init(false);

/// One JSON line on stdout (serialized: the reader and the worker both write).
pub fn send(value: anytype) void {
    out_mutex.lockUncancelable(io);
    defer out_mutex.unlock(io);
    @import("writer_drain.zig").writeJsonLine(&out_writer.interface, value);
}

pub fn sendError(id: u64, message: []const u8) void {
    send(.{ .id = id, .@"error" = message });
}

/// A progress line: the prompt's size after its eval, then the generation's
/// count so far (the client records them; the request's line ids keep them
/// apart from deltas and the final line).
pub fn sendStat(id: u64, prompt_tokens: usize, prompt_ms: u64, gen_tokens: usize, gen_ms: u64, cached_tokens: usize) void {
    send(.{ .id = id, .stage = "generating", .prompt_tokens = prompt_tokens, .processed_tokens = prompt_tokens, .cached_tokens = cached_tokens, .prompt_ms = prompt_ms, .gen_tokens = gen_tokens, .gen_ms = gen_ms });
}

/// The last line of a request (`done` or `error`).
pub fn sendFinal(value: anytype) void {
    busy.store(false, .release);
    send(value);
}

/// llama.cpp/ggml log lines: errors only, to stderr.
pub fn init(process_io: std.Io) void {
    io = process_io;
    out_writer = std.Io.File.stdout().writerStreaming(io, &out_buf);
}
