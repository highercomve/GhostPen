//! Research's video mode: what every part of it shares. Its limits, what a
//! caller hands in and gets back (`Options`, `Engines`, `Added`, the
//! progress events, the failure kinds) and `Run`, one import as its steps
//! see it. See src/research_video.zig for the mode itself.

const std = @import("std");
const store = @import("research_store.zig");

/// The biggest JPEG a frame may be: far more than one of `frame_long_side`
/// needs.
pub const max_frame_bytes = 1024 * 1024;
/// The biggest saved picture read back: frames were larger once.
pub const max_picture_bytes = @import("web_page.zig").max_image_bytes;

// ---- limits ----------------------------------------------------------------------------

/// The oldest yt-dlp accepted; newer ones are checked by what they can do.
pub const min_ytdlp_version = [3]u32{ 2025, 1, 1 };
/// The longest video taken (yt-dlp's filter and the local probe).
pub const max_duration_s: u64 = 3 * 60 * 60;
/// The biggest single download (`--max-filesize`).
pub const max_download_bytes: u64 = 2 * 1024 * 1024 * 1024;
/// A job folder bigger than this stops the download.
pub const max_job_bytes: u64 = 4 * 1024 * 1024 * 1024;
/// How long a download may take.
pub const download_timeout_ms: u64 = 45 * 60 * 1000;
/// How long one ffmpeg pass over the whole file may take.
pub const pass_timeout_ms: u64 = 60 * 60 * 1000;
/// More streams than this in one file is refused before any decoding.
pub const max_streams: usize = 64;
/// The most ffprobe may print (a file with thousands of streams or tags).
pub const max_probe_bytes: usize = 1024 * 1024;
/// The most the extracted audio may be: the longest media as 16 kHz mono
/// 16-bit, and a little for the header.
pub const max_wav_bytes: u64 = max_duration_s * sample_rate * 2 + 64 * 1024;
/// What ffmpeg may leave in a job folder beside a download: the WAV and
/// the frames.
pub const max_work_bytes: u64 = max_wav_bytes + max_frames * max_frame_bytes;
/// The containers ffmpeg and ffprobe may open. Playlists and scripts
/// (HLS, DASH, concat, SDP) are left out: they name other files.
pub const format_whitelist = "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mp3,wav,flac,ogg,aac,avi,mpegts,mpeg,asf,flv,aiff,caf,w64,amr";
pub const probe_timeout_ms: u64 = 60 * 1000;
pub const frame_timeout_ms: u64 = 60 * 1000;
pub const version_timeout_ms: u64 = 20 * 1000;

pub const sample_rate = 16000;
/// Transcription units: 5 minutes, ending in the quietest moment of their
/// last 15 s (as meetings do), each with its own time offset.
pub const unit_frames: u64 = sample_rate * 300;
pub const unit_search_frames: usize = sample_rate * 15;

/// ffmpeg's scene score above which a frame counts as a cut.
pub const scene_threshold: f64 = 0.3;
/// Scores below a cut add up; at this sum the picture has drifted enough
/// for a frame (a moving camera never makes a cut).
pub const drift_budget: f64 = 1.0;
/// Frames closer than this to the one before are dropped.
pub const frame_min_gap_ms: u64 = 4_000;
/// No stretch between two sampled frames is longer than this.
pub const frame_fill_ms: u64 = 10_000;
/// The most frames sampled per video (evenly spread when there are more).
pub const max_frames: usize = 600;
/// A frame that looks like one kept less than this before it is dropped.
/// Not longer: a slide can change its text and keep its look.
pub const same_window_ms: u64 = 30_000;
/// Two frames look the same when at most this many bits of their 64-bit
/// `Look` differ.
pub const same_look_bits = 5;
/// The longer side of a saved frame, in pixels: enough for a vision model
/// to read what is on screen.
pub const frame_long_side = 768;
/// How many ffmpeg run at once to grab frames.
pub const grabs_at_once: usize = 4;
/// So many frames refused in a row: the vision model is gone.
pub const max_refused_in_a_row: usize = 5;
/// A scene change is grabbed a little after it, past the transition.
pub const frame_settle_ms: u64 = 400;
/// A speaker turn is cut when it would run longer than this.
pub const max_turn_ms: u64 = 30_000;

pub const max_title_bytes = 300;

// ---- what callers see ------------------------------------------------------------------

pub const Stage = enum { acquiring, probing, transcribing, diarizing, describing, publishing };

/// One progress step: `percent` within acquiring and transcribing,
/// `index` of `total` frames while describing. While acquiring, `index` is
/// which stream is coming down (1 = the first; video and audio are
/// separate downloads, each with its own percentage).
pub const Event = struct {
    stage: Stage,
    percent: ?u8 = null,
    index: usize = 0,
    total: usize = 0,
};

/// Where progress goes (any thread).
pub const Sink = struct {
    ctx: ?*anyopaque = null,
    emitFn: ?*const fn (ctx: ?*anyopaque, event: Event) void = null,

    pub fn emit(self: Sink, event: Event) void {
        if (self.emitFn) |f| f(self.ctx, event);
    }
};

/// Why an import stopped. The first four are yt-dlp's (what the UI offers
/// next depends on them); the rest are GhostPen's own.
pub const Failure = enum {
    /// No yt-dlp: set it up, or attach the file.
    helper_missing,
    /// Too old, or broken by a YouTube change: update yt-dlp and retry.
    helper_outdated,
    /// Bot check, sign-in, DRM, live, too long or too big: no retry, attach the file.
    blocked,
    /// The network: retry later.
    network,
    /// No ffmpeg/ffprobe: a setup error.
    ffmpeg_missing,
    /// Not a YouTube video link or a readable media file.
    bad_input,
    cancelled,
    /// The speech model or the store failed, or nothing could be indexed.
    failed,
};

pub const Diag = struct {
    failure: Failure = .failed,
    message: []const u8 = "",
};

pub const Error = error{ VideoFailed, OutOfMemory };

pub fn fail(diag: *Diag, failure: Failure, message: []const u8) Error {
    diag.* = .{ .failure = failure, .message = message };
    return error.VideoFailed;
}

/// One stretch of speech; times in milliseconds from the start of the media.
pub const Seg = struct {
    start_ms: u64,
    end_ms: u64,
    /// The speaker's label within this source ("Speaker 1"); "" = unknown.
    speaker: []const u8 = "",
    text: []const u8,
};

pub const EngineError = error{ EngineFailed, OutOfMemory };

/// What a transcriber may look at while it works: it stops, with
/// `EngineFailed`, soon after the flag turns true.
pub const Cancel = ?*const std.atomic.Value(bool);

pub const TranscribeFn = *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, samples: []const f32, cancel: Cancel, why: *[]const u8) EngineError![]Seg;

/// The models behind the pipeline, as functions so tests run it with fakes.
/// `why` gets a sentence when one fails.
pub const Engines = struct {
    ctx: ?*anyopaque = null,
    /// Mono 16 kHz samples of one unit to segments, times from the unit's
    /// start; null = no speech model (frames only, when there are any). It
    /// is given the import's cancel flag, to stop inside a unit.
    transcribeFn: ?TranscribeFn,
    /// Why there is no transcriber, for the import's record.
    no_speech_reason: []const u8 = "no speech model is set up",
    /// Label `segs` (whole-file times) by voice from the 16 kHz mono WAV; null = no diarizer.
    diarizeFn: ?*const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, wav_path: []const u8, segs: []Seg, why: *[]const u8) EngineError!void = null,
    /// Describe one JPEG frame; null = no vision model.
    describeFn: ?*const fn (ctx: ?*anyopaque, arena: std.mem.Allocator, jpeg: []const u8, hint: []const u8, why: *[]const u8) EngineError![]const u8 = null,
    /// How many frames `describeFn` may be asked about at the same time,
    /// each from its own thread.
    describe_at_once: usize = 1,
    whisper_model: []const u8 = "",
    vision_model: []const u8 = "",
    /// Why there is no describer, for the import's record.
    no_vision_reason: []const u8 = "no vision model selected",
};

/// What to make again of a saved source; what isn't is taken from the
/// revision it has. The result is a new revision whatever comes out, but
/// never one that lost its speech or its frames to a failing model.
pub const Again = struct {
    source_id: i64,
    transcript: bool = false,
    /// Take new frames; they are always described.
    frames: bool = false,
    /// Describe the frames it has.
    descriptions: bool = false,
};

pub const Options = struct {
    /// The research library the import goes into.
    db_path: [:0]const u8,
    /// A YouTube link or a local path, as the user gave it.
    input: []const u8,
    collection: []const u8 = store.default_collection,
    env: *const std.process.Environ.Map,
    /// Describe sampled frames (off: a transcript-only import).
    describe_frames: bool = true,
    /// A saved source run again; null = an import.
    again: ?Again = null,
    cancel: ?*const std.atomic.Value(bool) = null,
    sink: Sink = .{},
    /// Tests: a shorter download deadline.
    download_timeout_ms: u64 = download_timeout_ms,
    /// Tests: a smaller job folder budget.
    max_job_bytes: u64 = max_job_bytes,
    /// Tests: called after the revision committed, before its frames move
    /// into place.
    after_commit: ?*const fn () void = null,
    /// Tests: the store fails after this many evidence rows.
    fail_after_evidence: ?usize = null,
};

pub const Added = struct {
    published: store.Published,
    title: []const u8,
    transcript_blocks: usize,
    frames_described: usize,
    /// What the import left out, and why (also in the revision's `meta`).
    skipped: []const []const u8,
};

/// One import as its steps see it: what they work with, where they report
/// and how they fail.
pub const Run = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    engines: Engines,
    opts: Options,
    diag: *Diag,

    /// Record why the import stops; the error to return.
    pub fn fail(run: Run, failure: Failure, message: []const u8) Error {
        return types_fail(run.diag, failure, message);
    }

    /// `fail` with a formatted message.
    pub fn failFmt(run: Run, failure: Failure, comptime fmt: []const u8, args: anytype) Error {
        return run.fail(failure, try std.fmt.allocPrint(run.arena, fmt, args));
    }

    pub fn cancelled(run: Run) bool {
        return if (run.opts.cancel) |c| c.load(.acquire) else false;
    }

    /// The failure of an import its user cancelled.
    pub fn stopped(run: Run) Error {
        return run.fail(.cancelled, "The import was cancelled.");
    }
};

const types_fail = fail;
