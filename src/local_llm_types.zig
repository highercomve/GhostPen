//! Configuration, requests, and results for the local model client.
const std = @import("std");

pub const Config = struct {
    /// The executable to run in helper mode (`--llm-helper`).
    exe: []const u8,
    /// The model file (.gguf).
    model: []const u8,
    /// Its vision projector (mmproj .gguf): images in `Chat.image`.
    mmproj: ?[]const u8 = null,
    /// A small embedding model (.gguf) for `embed`.
    embed_model: ?[]const u8 = null,
    ctx: u32 = 8192,
    /// The shortest context the runner may start with. It shortens `ctx`
    /// (down to 32k) when that lets the whole model fit on the GPU — every
    /// token of a split model runs at the CPU's speed — unless a request
    /// needs more: one that asks for a context, or a prompt that didn't fit
    /// the shortened one (`chatImpl` restarts the runner then).
    min_ctx: u32 = 0,
    gpu: bool = true,
    /// MoE models: the percentage of blocks whose expert weights stay in
    /// system RAM (100 = every expert; 0 = all on the GPU).
    moe_pct: u8 = 0,
    /// KV cache precision: f16, q8_0 or q4_0.
    kv_type: []const u8 = "q8_0",
    /// auto, on or off.
    flash_attn: []const u8 = "auto",
    idle_minutes: u32 = 10,
};

pub const Cancellation = struct {
    generation: *const std.atomic.Value(u64),
    started: u64,

    pub fn snapshot(generation: *const std.atomic.Value(u64)) Cancellation {
        return .{ .generation = generation, .started = generation.load(.acquire) };
    }

    pub fn cancelled(self: Cancellation) bool {
        return self.generation.load(.acquire) != self.started;
    }
};

pub const Chat = struct {
    cancellation: ?Cancellation = null,
    system: []const u8,
    user: []const u8,
    temperature: f64 = 0.2,
    /// The sampler past the temperature, for a `request` (the model
    /// service's agents); the defaults are llama.cpp's.
    sampling: Sampling = .{},
    think: bool = false,
    max_tokens: u32 = 2048,
    /// An image (PNG/JPEG bytes) before the text; needs `Config.mmproj`.
    image: ?[]const u8 = null,
    /// A JSON Schema the answer must match ("" = free text).
    schema: []const u8 = "",
    /// An OpenAI chat request (JSON) the model's own chat template renders,
    /// in place of `system` and `user`: the messages with their tool calls
    /// and results, the tools, response_format (the model service's agents).
    /// The answer is parsed back into content, reasoning and tool calls
    /// (`Result.message`).
    request: []const u8 = "",
    /// Keep the runner this long after the answer (0: stop it now); null:
    /// `Config.idle_minutes`.
    keep_alive_ms: ?u64 = null,
    /// The context this request needs, when more than `Config.ctx`: the
    /// runner restarts with it (and keeps it until it stops).
    ctx: ?u32 = null,
    observer: ?@import("ai_observer.zig").Observer = null,
};

/// llama.cpp's sampler steps (oriel's `ChatTemplates.Options`): nucleus
/// (top_p 1: off), the likeliest top_k tokens (0: all), min_p (0: off), and
/// penalties on tokens already generated (presence and frequency 0, repeat
/// 1: off).
pub const Sampling = struct {
    top_p: f32 = 0.95,
    top_k: i32 = 40,
    min_p: f32 = 0.05,
    presence_penalty: f32 = 0,
    frequency_penalty: f32 = 0,
    repeat_penalty: f32 = 1,
};

pub const Result = struct {
    text: []const u8,
    truncated: bool,
    cancelled: bool,
    /// The runner's report: tokens and wall-clock ms of the prompt and the
    /// generation (src/metrics.zig keeps the totals; the model service's
    /// `/metrics` serves them).
    prompt_tokens: u64 = 0,
    gen_tokens: u64 = 0,
    prompt_ms: u64 = 0,
    gen_ms: u64 = 0,
    /// `Chat.request`'s answer as an OpenAI message (JSON):
    /// {"role","content","reasoning_content","tool_calls":[{"name","arguments"}]}.
    message: ?[]const u8 = null,
};

pub const Error = error{ LocalFailed, OutOfMemory };
