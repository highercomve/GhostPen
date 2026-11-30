//! The whisper runner: GhostPen's own executable started as
//! `ghostpen --whisper-helper [--cpu]` by `models.zig`. A separate process so
//! the GPU backend (CUDA's runtime alone is hundreds of MB) and the model live
//! outside the app: loaded on the first transcription, not at startup, and
//! returned to the system when the runner stops after a while unused. A crash
//! or an out-of-memory in whisper.cpp can't take the app down either.
//!
//! Protocol: once the GPU backend is loaded the runner prints
//!
//!     {"ready":true,"gpu":"NVIDIA GeForce RTX 4070"}      ("gpu":null on the CPU)
//!
//! then reads requests from stdin, one at a time, each a JSON line:
//!
//!     {"id":1,"cmd":"load","model":"/…/ggml-small.bin"}
//!     {"id":2,"cmd":"transcribe","model":"/…","language":"auto","translate":false,
//!      "segments":false,"vad":"/…/ggml-silero-v6.2.0.bin","samples":96000}
//!
//! A transcribe line is followed by exactly `samples` mono 16 kHz f32 samples
//! as raw bytes (native byte order: the app and the runner are the same
//! executable on the same machine). Answers, one line each:
//!
//!     {"id":1,"loaded":true}
//!     {"id":2,"text":" Hello.","language":"en","segments":[{"start":0,"end":1.2,"text":" Hello."}]}
//!     {"id":2,"error":"…"}
//!
//! One model is resident at a time (a request for another swaps it). The
//! runner exits when stdin closes. whisper.cpp's errors go to stderr, which
//! GhostPen keeps for its error messages.

const std = @import("std");
const oriel = @import("oriel");
const whisper = oriel.whisper;

const c = whisper.c;

const Request = struct {
    id: u64 = 0,
    cmd: []const u8,
    model: []const u8 = "",
    language: []const u8 = "auto",
    translate: bool = false,
    segments: bool = false,
    /// Each segment's words with their times (whisper's token timestamps).
    words: bool = false,
    vad: ?[]const u8 = null,
    samples: u64 = 0,
};

const Word = struct { start: f64, end: f64, text: []const u8 };
const Segment = struct { start: f64, end: f64, text: []const u8, words: []const Word = &.{} };

/// A request line (paths and a language: small).
const max_line_bytes = 64 * 1024;
/// Three hours of audio (the transcription server takes whole recordings).
pub const max_samples: u64 = 3 * 60 * 60 * whisper.sample_rate;

var io: std.Io = undefined;
var out_buf: [16 * 1024]u8 = undefined;
var out_writer: std.Io.File.Writer = undefined;

/// One JSON line on stdout.
fn send(value: anytype) void {
    const w = &out_writer.interface;
    std.json.Stringify.value(value, .{}, w) catch return;
    w.writeByte('\n') catch return;
    w.flush() catch return;
}

fn sendError(id: u64, message: []const u8) void {
    send(.{ .id = id, .@"error" = message });
}

const Loaded = struct {
    ctx: whisper.Context,
    path: []u8,
    /// Loaded with DTW token timestamps (`ensureModelFor`).
    dtw: bool = false,
};

extern fn ggml_set_abort_callback(callback: ?*const fn ([*:0]const u8) callconv(.c) void) ?*const fn ([*:0]const u8) callconv(.c) void;

fn exitOnAbort(message: [*:0]const u8) callconv(.c) void {
    std.debug.print("ggml: {s}\n", .{std.mem.span(message)});
    std.process.exit(70);
}

pub fn main(process_io: std.Io, gpa: std.mem.Allocator, args: []const []const u8) u8 {
    io = process_io;
    out_writer = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var cpu = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--cpu")) cpu = true;
    }

    whisper.silenceLogs();
    // ggml aborts on a GPU allocation it can't make (the GPU is full: a
    // built-in model holds it). Exit instead of abort(): models.zig reads the
    // message on stderr and retries on the CPU either way, and the desktop
    // doesn't report a crash (with a core dump) each time.
    _ = ggml_set_abort_callback(&exitOnAbort);
    const gpus: usize = if (cpu) 0 else oriel.ggml_gpu.load(io);
    send(.{ .ready = true, .gpu = if (gpus > 0) (oriel.ggml_gpu.gpuName() orelse "GPU") else null });

    var in_buf: [max_line_bytes]u8 = undefined;
    var in_reader = std.Io.File.stdin().readerStreaming(io, &in_buf);
    const in = &in_reader.interface;

    var loaded: ?Loaded = null;
    defer if (loaded) |l| {
        l.ctx.deinit();
        gpa.free(l.path);
    };

    while (true) {
        const line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                // Not ours: without its length the samples that may follow
                // can't be skipped, so the stream is lost.
                sendError(0, "request line too long");
                return 1;
            },
            else => return 0,
        } orelse return 0; // stdin closed: GhostPen quit or stopped the runner

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const req = std.json.parseFromSliceLeaky(Request, arena, line, .{ .ignore_unknown_fields = true }) catch {
            sendError(0, "bad request line");
            return 1; // a transcribe's samples may follow: the stream is lost
        };

        if (std.mem.eql(u8, req.cmd, "load")) {
            _ = ensureModel(gpa, &loaded, req.model) catch |err| {
                sendError(req.id, modelError(err));
                continue;
            };
            send(.{ .id = req.id, .loaded = true });
        } else if (std.mem.eql(u8, req.cmd, "unload")) {
            if (loaded) |l| {
                l.ctx.deinit();
                gpa.free(l.path);
                loaded = null;
            }
            send(.{ .id = req.id, .unloaded = true });
        } else if (std.mem.eql(u8, req.cmd, "transcribe")) {
            if (req.samples > max_samples) {
                sendError(req.id, "audio too long");
                return 1; // the samples can't be skipped without reading them all
            }
            const samples = arena.alloc(f32, @intCast(req.samples)) catch {
                sendError(req.id, "out of memory");
                return 1;
            };
            in.readSliceAll(std.mem.sliceAsBytes(samples)) catch return 0;
            const ctx = ensureModelFor(gpa, &loaded, req.model, req.words) catch |err| {
                sendError(req.id, modelError(err));
                continue;
            };
            transcribe(arena, ctx, req, samples) catch |err| sendError(req.id, switch (err) {
                error.OutOfMemory => "out of memory",
                else => "transcription failed",
            });
        } else {
            sendError(req.id, "unknown command");
        }
    }
}

fn modelError(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.NoModel => "no model given",
        else => "could not load the model (a damaged file, or not enough memory)",
    };
}

/// The model at `path`, loaded (swapping out another) unless it's resident.
fn ensureModel(gpa: std.mem.Allocator, loaded: *?Loaded, path: []const u8) !whisper.Context {
    return ensureModelFor(gpa, loaded, path, false);
}

/// `words`: the model with DTW token timestamps (word times aligned on the
/// audio; whisper's own token times drift across a long segment). That
/// needs flash attention off, so captions keep a context without it and a
/// meeting's save loads this one.
fn ensureModelFor(gpa: std.mem.Allocator, loaded: *?Loaded, path: []const u8, words: bool) !whisper.Context {
    if (path.len == 0) return error.NoModel;
    if (loaded.*) |l| if (std.mem.eql(u8, l.path, path) and l.dtw == words) return l.ctx;
    const pz = try gpa.dupeZ(u8, path);
    defer gpa.free(pz);
    // One model at a time (GPU memory): the old one goes first.
    if (loaded.*) |l| {
        l.ctx.deinit();
        gpa.free(l.path);
        loaded.* = null;
    }
    var params = whisper.contextDefaultParams();
    if (words) if (alignmentHeads(std.fs.path.basename(path))) |preset| {
        params.dtw_token_timestamps = true;
        params.dtw_aheads_preset = preset;
        params.flash_attn = false;
    };
    const ctx = try whisper.loadModel(pz, params);
    errdefer ctx.deinit();
    loaded.* = .{ .ctx = ctx, .path = try gpa.dupe(u8, path), .dtw = words };
    return ctx;
}

/// whisper.cpp's alignment heads for a model file ("ggml-large-v3-turbo-q5_0.bin"),
/// or null for one it has none for (its words keep whisper's own times).
fn alignmentHeads(file: []const u8) ?c.enum_whisper_alignment_heads_preset {
    const name = if (std.mem.startsWith(u8, file, "ggml-")) file["ggml-".len..] else file;
    const presets = [_]struct { prefix: []const u8, preset: c.enum_whisper_alignment_heads_preset }{
        // Longest first: "large-v3-turbo" before "large-v3", ".en" before the rest.
        .{ .prefix = "large-v3-turbo", .preset = c.WHISPER_AHEADS_LARGE_V3_TURBO },
        .{ .prefix = "large-v3", .preset = c.WHISPER_AHEADS_LARGE_V3 },
        .{ .prefix = "large-v2", .preset = c.WHISPER_AHEADS_LARGE_V2 },
        .{ .prefix = "large-v1", .preset = c.WHISPER_AHEADS_LARGE_V1 },
        .{ .prefix = "medium.en", .preset = c.WHISPER_AHEADS_MEDIUM_EN },
        .{ .prefix = "medium", .preset = c.WHISPER_AHEADS_MEDIUM },
        .{ .prefix = "small.en", .preset = c.WHISPER_AHEADS_SMALL_EN },
        .{ .prefix = "small", .preset = c.WHISPER_AHEADS_SMALL },
        .{ .prefix = "base.en", .preset = c.WHISPER_AHEADS_BASE_EN },
        .{ .prefix = "base", .preset = c.WHISPER_AHEADS_BASE },
        .{ .prefix = "tiny.en", .preset = c.WHISPER_AHEADS_TINY_EN },
        .{ .prefix = "tiny", .preset = c.WHISPER_AHEADS_TINY },
    };
    for (presets) |p| if (std.mem.startsWith(u8, name, p.prefix)) return p.preset;
    return null;
}

fn threads() c_int {
    return @intCast(@min(std.Thread.getCpuCount() catch 4, 8));
}

/// A segment's words from its tokens: a token starting with a space starts
/// a word; special tokens (timestamps, end of text) are skipped. Times in
/// seconds, like the segments'. With DTW (`t_dtw` set) a word starts at
/// its first token's aligned time and ends where the next word starts.
fn segmentWords(arena: std.mem.Allocator, ctx: whisper.Context, seg: c_int) ![]const Word {
    const eot = c.whisper_token_eot(ctx.handle);
    var out: std.ArrayList(Word) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var start: f64 = 0;
    var end: f64 = 0;
    var dtw = false;
    const n: usize = @intCast(@max(0, c.whisper_full_n_tokens(ctx.handle, seg)));
    for (0..n) |k| {
        const data = c.whisper_full_get_token_data(ctx.handle, seg, @intCast(k));
        if (data.id >= eot) continue;
        const piece: []const u8 = if (c.whisper_full_get_token_text(ctx.handle, seg, @intCast(k))) |x| std.mem.span(x) else continue;
        if (piece.len == 0) continue;
        dtw = data.t_dtw >= 0;
        const t0 = @as(f64, @floatFromInt(if (dtw) data.t_dtw else data.t0)) / 100.0;
        const t1 = @as(f64, @floatFromInt(data.t1)) / 100.0;
        if (piece[0] == ' ' and cur.items.len > 0) {
            try out.append(arena, .{ .start = start, .end = if (dtw) t0 else end, .text = try cur.toOwnedSlice(arena) });
        }
        if (cur.items.len == 0) start = t0;
        try cur.appendSlice(arena, std.mem.trimStart(u8, piece, " "));
        end = if (dtw) @max(t0, start) else t1;
    }
    if (cur.items.len > 0) {
        // The last word: to the segment's end (DTW gives starts only).
        const seg_end = @as(f64, @floatFromInt(c.whisper_full_get_segment_t1(ctx.handle, seg))) / 100.0;
        try out.append(arena, .{ .start = start, .end = if (dtw) @max(start + 0.2, @min(seg_end, start + 1.5)) else end, .text = try cur.toOwnedSlice(arena) });
    }
    return out.items;
}

/// A language list ("es,en"): the likeliest of them for `samples`, by
/// whisper's own detector (it scores every language on the first 30 s).
/// Short or noisy speech often scores a third language best; restricted to
/// the ones the speaker uses, the pick is right far more often. Null when
/// detection fails (the caller falls back to "auto").
fn pickLanguage(ctx: whisper.Context, samples: []const f32, n_samples: c_int, list: []const u8) ?[]const u8 {
    if (c.whisper_pcm_to_mel(ctx.handle, samples.ptr, n_samples, threads()) != 0) return null;
    var probs: [128]f32 = undefined;
    const n_langs: usize = @intCast(c.whisper_lang_max_id() + 1);
    if (n_langs > probs.len) return null;
    if (c.whisper_lang_auto_detect(ctx.handle, 0, threads(), &probs) < 0) return null;
    var best: ?[]const u8 = null;
    var best_p: f32 = -1;
    var it = std.mem.tokenizeAny(u8, list, ", ");
    while (it.next()) |code| {
        var buf: [16]u8 = undefined;
        if (code.len >= buf.len) continue;
        @memcpy(buf[0..code.len], code);
        buf[code.len] = 0;
        const id = c.whisper_lang_id(buf[0..code.len :0].ptr);
        if (id < 0) continue;
        const p = probs[@intCast(id)];
        if (p > best_p) {
            best_p = p;
            best = code;
        }
    }
    return best;
}

fn transcribe(arena: std.mem.Allocator, ctx: whisper.Context, req: Request, samples: []const f32) !void {
    const n_samples = std.math.cast(c_int, samples.len) orelse return error.AudioTooLong;
    const asked = if (req.language.len == 0) "auto" else req.language;
    const chosen = if (std.mem.indexOfScalar(u8, asked, ',') != null)
        pickLanguage(ctx, samples, n_samples, asked) orelse "auto"
    else
        asked;
    const lang = try arena.dupeZ(u8, chosen);
    const vad: ?[:0]const u8 = if (req.vad) |v| try arena.dupeZ(u8, v) else null;
    // With VAD, whisper.cpp maps segment times back onto the original audio.
    var p = whisper.fullParams(.{ .language = lang, .translate = req.translate, .threads = threads(), .vad_model = vad });
    p.token_timestamps = req.words;
    if (c.whisper_full(ctx.handle, p, samples.ptr, n_samples) != 0) return error.TranscribeFailed;

    const n: usize = @intCast(@max(0, c.whisper_full_n_segments(ctx.handle)));
    var text: std.ArrayList(u8) = .empty;
    const segments = try arena.alloc(Segment, if (req.segments) n else 0);
    for (0..n) |i| {
        const idx: c_int = @intCast(i);
        const t: []const u8 = if (c.whisper_full_get_segment_text(ctx.handle, idx)) |x| std.mem.span(x) else "";
        try text.appendSlice(arena, t);
        if (req.segments) segments[i] = .{
            // whisper counts in 10 ms steps
            .start = @as(f64, @floatFromInt(c.whisper_full_get_segment_t0(ctx.handle, idx))) / 100.0,
            .end = @as(f64, @floatFromInt(c.whisper_full_get_segment_t1(ctx.handle, idx))) / 100.0,
            .text = t,
            .words = if (req.words) try segmentWords(arena, ctx, idx) else &.{},
        };
    }
    const lang_id = c.whisper_full_lang_id(ctx.handle);
    const detected: []const u8 = if (lang_id >= 0) (if (c.whisper_lang_str(lang_id)) |l| std.mem.span(l) else "") else "";
    send(.{ .id = req.id, .text = text.items, .language = detected, .segments = segments });
}
