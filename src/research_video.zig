//! Research's video mode: a YouTube link (downloaded with the user's own
//! yt-dlp) or a local video/audio file becomes searchable evidence. One
//! revision holds the speech as speaker turns with times (`.transcript`,
//! `.automated`) and descriptions of sampled frames by the vision model the
//! user picked (`.frame`, `.generated`, `media` = the frame's managed file).
//!
//! The pipeline is GhostPen's own (no GhostReel): ffprobe for the media
//! facts, ffmpeg for 16 kHz mono audio and for frames, the whisper runner
//! (src/models.zig) in bounded units, the meetings' diarizer
//! (src/speakers.zig) once over the whole audio so speaker labels stay the
//! same across units, and the model service for frames
//! (src/research_vision.zig).
//!
//! yt-dlp runs with fixed arguments only, built from the validated
//! 11-character video id: no config, cookies or plugins, one extractor, one
//! video. The egress proxy of the Research plan doesn't exist yet, so there
//! is no `--proxy`: what bounds the request is that the only URL yt-dlp is
//! ever given is the rebuilt `https://www.youtube.com/watch?v=<id>`.
//!
//! This file is the mode's face: what callers name, and `Real`, GhostPen's
//! own models behind the pipeline. The work is in its parts:
//! research_video_ytdlp.zig (links, the helper, the download),
//! research_video_media.zig (ffprobe and ffmpeg),
//! research_video_pipeline.zig (one import, step by step),
//! research_video_publish.zig (the revision and its pictures) and
//! research_video_tool.zig (running a helper), over the shared types of
//! research_video_types.zig.

const std = @import("std");
const types = @import("research_video_types.zig");
const tool = @import("research_video_tool.zig");
const ytdlp = @import("research_video_ytdlp.zig");
const ffmpeg = @import("research_video_media.zig");
const pipeline = @import("research_video_pipeline.zig");
const publishing = @import("research_video_publish.zig");
const vision = @import("research_vision.zig");
const meeting_store = @import("meeting_store.zig");

pub const Stage = types.Stage;
pub const Event = types.Event;
pub const Sink = types.Sink;
pub const Failure = types.Failure;
pub const Diag = types.Diag;
pub const Error = types.Error;
pub const Seg = types.Seg;
pub const EngineError = types.EngineError;
pub const Engines = types.Engines;
pub const Options = types.Options;
pub const Added = types.Added;

pub const isLink = ytdlp.isLink;
pub const youtubeId = ytdlp.youtubeId;
pub const findOnPath = tool.findOnPath;
pub const findFfmpeg = ffmpeg.findFfmpeg;
pub const mediaPath = publishing.mediaPath;
pub const ytdlpPathSetting = publishing.ytdlpPathSetting;
pub const sweepJobs = pipeline.sweepJobs;
pub const addVideo = pipeline.addVideo;
pub const Again = types.Again;

/// What the Video tab shows before an import.
pub const HelperStatus = struct {
    ytdlp: ytdlp.YtDlpState,
    ytdlp_version: []const u8,
    ytdlp_path: []const u8,
    ytdlp_message: []const u8,
    min_ytdlp_version: []const u8,
    ffmpeg: bool,
    ffmpeg_path: []const u8,
    /// "deno", "node" or "" (YouTube needs one with current yt-dlp).
    js_runtime: []const u8,
};

pub fn helperStatus(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, ytdlp_override: []const u8) error{OutOfMemory}!HelperStatus {
    const helper = try ytdlp.checkYtDlp(io, arena, env, ytdlp_override, null);
    const found = try ffmpeg.findFfmpeg(io, arena, env);
    const js = try ytdlp.findJsRuntime(io, arena, env);
    const min = types.min_ytdlp_version;
    return .{
        .ytdlp = helper.state,
        .ytdlp_version = helper.version,
        .ytdlp_path = helper.path,
        .ytdlp_message = helper.message,
        .min_ytdlp_version = try std.fmt.allocPrint(arena, "{d}.{d:0>2}.{d:0>2}", .{ min[0], min[1], min[2] }),
        .ffmpeg = found != null,
        .ffmpeg_path = if (found) |f| f.ffmpeg else "",
        .js_runtime = if (js) |j| j.name else "",
    };
}

// ---- the real engines ------------------------------------------------------------------

/// GhostPen's own models behind `Engines`: the whisper runner, the
/// meetings' speaker model and the selected vision profile. The
/// process must have set up the app services (src/app_services.zig) and
/// `models.helper_exe` (the desktop app does; the CLI does before it calls).
pub const Real = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// The whisper model's id (Settings → captions).
    whisper_model: []const u8,
    /// False when that model isn't downloaded: the import is frames only.
    whisper_ready: bool = true,
    /// An oriel.speakers catalog id; "" = the default.
    speaker_model: []const u8 = "",
    /// The profile that describes frames; null = none (transcript only).
    vision_profile: ?vision.Profile = null,
    vision_cancel: ?*const std.atomic.Value(bool) = null,
    no_vision_reason: []const u8 = "no vision profile selected",
    /// What tells the voices apart; null when this build has none.
    diarizer: ?Diarizer = null,

    /// The meetings' speaker step, passed in by the front end: it lives
    /// above this module (src/speakers.zig reads the app's state).
    pub const Diarizer = struct {
        /// The model used when `speaker_model` is "".
        default_model: []const u8,
        /// Label `meeting`'s segments "s1", "s2", … by voice.
        findFn: *const fn (arena: std.mem.Allocator, meeting: *meeting_store.Meeting, wav_path: []const u8, model: []const u8) anyerror!void,
    };

    const models = @import("models.zig");

    pub fn engines(self: *Real) Engines {
        return .{
            .ctx = self,
            .transcribeFn = if (self.whisper_ready) transcribe else null,
            .no_speech_reason = "the speech model isn't downloaded (download it in Settings)",
            .diarizeFn = if (self.diarizer != null) diarize else null,
            .describeFn = if (self.vision_profile != null) describe else null,
            .describe_at_once = if (self.vision_profile) |profile| describeAtOnce(profile) else 1,
            .whisper_model = self.whisper_model,
            .vision_model = if (self.vision_profile) |profile| profile.model else "",
            .no_vision_reason = self.no_vision_reason,
        };
    }

    /// A server answers several requests at once, or queues them; this
    /// computer's own model takes one at a time.
    fn describeAtOnce(profile: vision.Profile) usize {
        return if (profile.isLocal() or profile.isSystem()) 1 else 4;
    }

    /// One unit through the whisper runner. With a cancel flag the runner
    /// is given up (killed) soon after the flag turns true, not when the
    /// unit is done.
    fn transcribe(ctx: ?*anyopaque, arena: std.mem.Allocator, samples: []const f32, cancel: types.Cancel, why: *[]const u8) EngineError![]Seg {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        const heard = (if (cancel) |flag|
            models.transcribeSegmentsUntil(self.io, self.gpa, arena, self.whisper_model, samples, flag)
        else
            models.transcribeSegments(self.io, self.gpa, arena, .{ .id = self.whisper_model, .samples = samples })) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            why.* = switch (err) {
                error.ModelNotFound => try std.fmt.allocPrint(arena, "The speech model \"{s}\" isn't downloaded: download it in Settings, then import again.", .{self.whisper_model}),
                else => try std.fmt.allocPrint(arena, "The speech model failed on this audio ({s}).", .{@errorName(err)}),
            };
            return error.EngineFailed;
        };
        const segs = try arena.alloc(Seg, heard.segments.len);
        for (segs, heard.segments) |*seg, said| seg.* = .{
            .start_ms = @intFromFloat(@max(0, said.start) * 1000),
            .end_ms = @intFromFloat(@max(0, said.end) * 1000),
            .text = said.text,
        };
        return segs;
    }

    /// Once over the whole audio, so "Speaker 2" is the same voice in every unit.
    fn diarize(ctx: ?*anyopaque, arena: std.mem.Allocator, wav_path: []const u8, segs: []Seg, why: *[]const u8) EngineError!void {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        const lines = try arena.alloc(meeting_store.Segment, segs.len);
        for (lines, segs) |*line, seg| line.* = .{
            .start = @as(f64, @floatFromInt(seg.start_ms)) / 1000,
            .end = @as(f64, @floatFromInt(seg.end_ms)) / 1000,
            .speaker = "s1",
            .text = seg.text,
        };
        var meeting: meeting_store.Meeting = .{ .segments = lines };
        const diarizer = self.diarizer.?;
        const model = if (self.speaker_model.len > 0) self.speaker_model else diarizer.default_model;
        diarizer.findFn(arena, &meeting, wav_path, model) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            why.* = try std.fmt.allocPrint(arena, "the speaker model failed ({s})", .{@errorName(err)});
            return error.EngineFailed;
        };
        if (meeting.segments.len != segs.len) return;
        // Labels local to this source: "s2" is "Speaker 2", whoever GhostPen
        // knows that voice as elsewhere.
        for (segs, meeting.segments) |*seg, line| {
            const n = if (line.speaker.len > 1 and line.speaker[0] == 's') std.fmt.parseInt(u32, line.speaker[1..], 10) catch 1 else 1;
            seg.speaker = try std.fmt.allocPrint(arena, "Speaker {d}", .{n});
        }
    }

    fn describe(ctx: ?*anyopaque, arena: std.mem.Allocator, jpeg: []const u8, hint: []const u8, why: *[]const u8) EngineError![]const u8 {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        var diag: vision.Diag = .{};
        const client: vision.Client = .{ .io = self.io, .gpa = self.gpa, .profile = self.vision_profile.?, .cancel = self.vision_cancel };
        const text = vision.describe(client, scratch.allocator(), .{ .bytes = jpeg, .mime = "image/jpeg", .hint = hint }, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                why.* = if (diag.message.len > 0) try arena.dupe(u8, diag.message) else "the vision profile failed";
                return error.EngineFailed;
            },
        };
        return arena.dupe(u8, text);
    }
};
