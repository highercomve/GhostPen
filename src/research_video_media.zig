//! Research's video mode: ffprobe and ffmpeg. Finding them, reading a
//! file's facts (and refusing what GhostPen won't decode before anything
//! is decoded), the 16 kHz mono audio the speech model hears, the times of
//! scene changes and single frames as JPEGs.

const std = @import("std");
const types = @import("research_video_types.zig");
const tool = @import("research_video_tool.zig");

const log = std.log.scoped(.research_video);
const Run = types.Run;
const Error = types.Error;
const max_duration_s = types.max_duration_s;
const max_streams = types.max_streams;
const max_frames = types.max_frames;
const max_wav_bytes = types.max_wav_bytes;
const format_whitelist = types.format_whitelist;
const frame_min_gap_ms = types.frame_min_gap_ms;
const frame_fill_ms = types.frame_fill_ms;
const frame_settle_ms = types.frame_settle_ms;

pub const Ffmpeg = struct { ffmpeg: []const u8, ffprobe: []const u8 };

/// The program called `name`: `env[override]` when that is one, else in
/// the folder `beside`, else on PATH. null = not set up.
fn findProgram(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, comptime name: []const u8, override: []const u8, beside: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    if (env.get(override)) |p| if (tool.isProgram(io, p)) return p;
    if (beside) |d| {
        const p = try std.fs.path.join(arena, &.{ d, name ++ tool.exe_suffix });
        if (tool.isProgram(io, p)) return p;
    }
    return tool.findOnPath(io, arena, env, name);
}

/// ffmpeg and ffprobe: the GHOSTPEN_FFMPEG / GHOSTPEN_FFPROBE overrides,
/// else beside GhostPen's executable (a bundled build), else on PATH.
/// ffprobe is also looked for beside the ffmpeg found. null = not set up.
pub fn findFfmpeg(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!?Ffmpeg {
    const self_dir: ?[]const u8 = if (std.process.executablePathAlloc(io, arena)) |exe| std.fs.path.dirname(exe) else |_| null;
    const ffmpeg = (try findProgram(io, arena, env, "ffmpeg", "GHOSTPEN_FFMPEG", self_dir)) orelse return null;
    const ffprobe = (try findProgram(io, arena, env, "ffprobe", "GHOSTPEN_FFPROBE", std.fs.path.dirname(ffmpeg))) orelse return null;
    return .{ .ffmpeg = ffmpeg, .ffprobe = ffprobe };
}

// ---- media facts -----------------------------------------------------------------------

pub const Media = struct {
    duration_ms: u64,
    has_audio: bool,
    /// A moving picture (an audio file's cover art isn't one).
    has_video: bool,
    /// The container's index of the first moving picture: the stream frames
    /// come from (never the cover art, wherever it sits).
    video_stream: u32 = 0,
};

/// Why a probed file is turned down before anything is decoded.
pub const Refusal = enum {
    /// Not ffprobe's JSON, or no audio or video in it.
    unreadable,
    too_many_streams,
    /// No duration, or one that isn't a positive finite number.
    no_duration,
    too_long,
    /// A playlist or script format, which names other files.
    container,
};

pub const Probed = union(enum) { media: Media, refused: Refusal };

/// True when one of the comma-separated names in `names` is in `list`.
fn inList(names: []const u8, list: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, names, ',');
    while (it.next()) |name| {
        var allowed = std.mem.tokenizeScalar(u8, list, ',');
        while (allowed.next()) |ok| if (std.mem.eql(u8, name, ok)) return true;
    }
    return false;
}

/// What ffprobe's JSON holds, as far as it is read.
const RawProbe = struct {
    streams: []const RawStream = &.{},
    format: struct { duration: ?[]const u8 = null, format_name: ?[]const u8 = null, nb_streams: ?i64 = null } = .{},

    const RawStream = struct {
        index: ?i64 = null,
        codec_type: ?[]const u8 = null,
        duration: ?[]const u8 = null,
        disposition: struct { attached_pic: i64 = 0 } = .{},
    };
};

fn parseSeconds(text: []const u8) f64 {
    return std.fmt.parseFloat(f64, text) catch std.math.nan(f64);
}

/// What the streams are: audio, a moving picture (and which stream it
/// is), and the longest stream's length in seconds when one says it.
/// null for a moving picture whose index isn't one.
const Streams = struct { has_audio: bool = false, has_video: bool = false, video_stream: u32 = 0, longest_s: ?f64 = null };

fn readStreams(streams: []const RawProbe.RawStream) ?Streams {
    var out: Streams = .{};
    for (streams, 0..) |stream, n| {
        const kind = stream.codec_type orelse continue;
        if (std.mem.eql(u8, kind, "audio")) out.has_audio = true;
        if (std.mem.eql(u8, kind, "video") and stream.disposition.attached_pic == 0 and !out.has_video) {
            out.has_video = true;
            const index = stream.index orelse @as(i64, @intCast(n));
            if (index < 0 or index >= max_streams) return null;
            out.video_stream = @intCast(index);
        }
        if (stream.duration) |d| out.longest_s = if (out.longest_s) |have| @max(have, parseSeconds(d)) else parseSeconds(d);
    }
    return out;
}

/// ffprobe's `-show_format -show_streams -of json` output, checked: the
/// stream count, the container and the duration are within what GhostPen
/// decodes, or the file is refused.
pub fn parseProbe(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Probed {
    const raw = std.json.parseFromSliceLeaky(RawProbe, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = .unreadable },
    };
    if (raw.streams.len > max_streams or (raw.format.nb_streams orelse 0) > max_streams) return .{ .refused = .too_many_streams };
    if (raw.format.format_name) |name| if (!inList(name, format_whitelist)) return .{ .refused = .container };
    const streams = readStreams(raw.streams) orelse return .{ .refused = .unreadable };
    if (!streams.has_audio and !streams.has_video) return .{ .refused = .unreadable };
    // The container's duration; without one, the longest stream's.
    const s = (if (raw.format.duration) |d| parseSeconds(d) else streams.longest_s) orelse return .{ .refused = .no_duration };
    // NaN, an infinity, zero or less: not a length anything is cut by.
    if (!std.math.isFinite(s) or !(s > 0)) return .{ .refused = .no_duration };
    if (s > @as(f64, @floatFromInt(max_duration_s))) return .{ .refused = .too_long };
    return .{ .media = .{
        .duration_ms = @max(1, @as(u64, @intFromFloat(s * 1000))),
        .has_audio = streams.has_audio,
        .has_video = streams.has_video,
        .video_stream = streams.video_stream,
    } };
}

/// ffmpeg's and ffprobe's arguments before `-i`: no prompts, only local
/// files (a playlist-like file can't make them fetch from the network) and
/// only containers that hold their own media (none that name other files).
const ffmpeg_head = [_][]const u8{ "-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file", "-format_whitelist", format_whitelist };

/// One run of ffprobe or ffmpeg (`name`, for the message when it can't be
/// started). A cancel is a failure here; anything else the caller reads.
fn runFf(run: Run, comptime name: []const u8, argv: []const []const u8, limits: tool.RunLimits) Error!tool.RunResult {
    var bounded = limits;
    bounded.cancel = run.opts.cancel;
    const ran = tool.runTool(run.io, run.arena, argv, null, bounded, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => return run.fail(.ffmpeg_missing, name ++ " couldn't be started."),
    };
    if (ran.stop == .cancelled) return run.stopped();
    return ran;
}

/// The facts of the file at `path`, or the run fails with why it is refused.
pub fn probe(run: Run, tools: Ffmpeg, path: []const u8) Error!Media {
    const ran = try runFf(run, "ffprobe", &.{
        tools.ffprobe, "-v", "error", "-protocol_whitelist", "file", "-format_whitelist", format_whitelist, "-show_format", "-show_streams", "-of", "json", path,
    }, .{ .timeout_ms = types.probe_timeout_ms, .stdout_limit = types.max_probe_bytes });
    if (!ran.ok) return run.fail(.bad_input, "That file isn't video or audio ffmpeg can read.");
    return switch (try parseProbe(run.arena, ran.stdout)) {
        .media => |media| media,
        .refused => |why| switch (why) {
            .unreadable => run.fail(.bad_input, "That file has no audio or video ffmpeg can read."),
            .too_many_streams => run.failFmt(.bad_input, "That file has more than {d} streams: export the one video and audio track and attach that.", .{max_streams}),
            .no_duration => run.fail(.bad_input, "That file doesn't say how long it is: convert it to MP4 or MKV and attach that."),
            .too_long => run.failFmt(.blocked, "That media is longer than {d} hours: cut it into parts and attach them.", .{max_duration_s / 3600}),
            .container => run.fail(.bad_input, "That file is a playlist, not media: attach the video or audio file itself."),
        },
    };
}

/// What bounds one ffmpeg pass: its deadline, and the job folder it writes
/// into (null for a pass that writes nothing).
const Pass = struct {
    timeout_ms: u64,
    job_dir: ?[]const u8 = null,
};

/// Run one ffmpeg pass to its end. A cancel, and a pass stopped for what
/// it wrote, are failures here; anything else the caller reads from `ok`.
fn ffmpegRun(run: Run, argv: []const []const u8, pass: Pass) Error!tool.RunResult {
    const ran = try runFf(run, "ffmpeg", argv, .{
        .timeout_ms = pass.timeout_ms,
        .stdout_limit = 8 * 1024 * 1024,
        .watch_dir = pass.job_dir,
        // Beside a download of at most the job's budget.
        .max_dir_bytes = run.opts.max_job_bytes +| types.max_work_bytes,
    });
    if (ran.stop == .disk) return run.fail(.blocked, "ffmpeg wrote more than this media can hold and was stopped.");
    return ran;
}

/// The longest media as ffmpeg's `-t`: no pass decodes past it, whatever
/// the file said about its length.
const max_duration_arg = std.fmt.comptimePrint("{d}", .{max_duration_s});

/// The media file one import works on, and where its work goes.
pub const Input = struct {
    tools: Ffmpeg,
    /// The media file.
    path: []const u8,
    media: Media,
    /// The import's working folder.
    job_dir: []const u8,
};

/// The first audio track as 16 kHz mono 16-bit WAV at `out`, on the
/// container's clock: a track that starts late is padded with silence
/// (`first_pts=0`), so a turn's time is the same moment a frame's is.
pub fn extractAudio(run: Run, input: Input, out: []const u8) Error!void {
    const argv = try std.mem.concat(run.arena, []const u8, &.{
        &.{input.tools.ffmpeg}, &ffmpeg_head,
        &.{
            "-i",  input.path,                                     "-map", "0:a:0", "-vn",  "-sn",       "-af", "aresample=async=1:first_pts=0",
            "-ac", "1",                                            "-ar",  "16000", "-c:a", "pcm_s16le", "-t",  max_duration_arg,
            "-fs", std.fmt.comptimePrint("{d}", .{max_wav_bytes}), "-y",   out,
        },
    });
    const ran = try ffmpegRun(run, argv, .{ .timeout_ms = types.pass_timeout_ms, .job_dir = input.job_dir });
    if (!ran.ok) {
        log.warn("ffmpeg audio: {s}", .{tool.lastLine(ran.stderr)});
        return run.fail(.bad_input, "ffmpeg couldn't read that file's audio.");
    }
    const st = std.Io.Dir.cwd().statFile(run.io, out, .{}) catch return run.fail(.bad_input, "ffmpeg couldn't read that file's audio.");
    if (st.size > max_wav_bytes + 64 * 1024) return run.fail(.blocked, "That media's audio is longer than GhostPen takes: cut it into parts and attach them.");
}

// ---- frames ----------------------------------------------------------------------------

/// The times (ms) in ffmpeg's `metadata=print` output: one `pts_time:` per
/// selected frame.
pub fn parseSceneTimes(arena: std.mem.Allocator, output: []const u8) error{OutOfMemory}![]u64 {
    const mark = "pts_time:";
    var times: std.ArrayList(u64) = .empty;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, output, from, mark)) |at| {
        const start = at + mark.len;
        const end = std.mem.indexOfAnyPos(u8, output, start, " \t\r\n") orelse output.len;
        from = end;
        const seconds = std.fmt.parseFloat(f64, output[start..end]) catch continue;
        if (seconds >= 0 and seconds < 1e9) try times.append(arena, @intFromFloat(seconds * 1000));
    }
    return times.items;
}

/// Which frames to describe: the opening one, each scene change at least
/// `frame_min_gap_ms` after the one kept before it, one every
/// `frame_fill_ms` of a stretch without any (as long as the next kept
/// frame is `frame_min_gap_ms` away), and at most `max_frames` of those,
/// evenly spread. Sorted; all inside the media.
pub fn selectFrames(arena: std.mem.Allocator, scene_ms: []const u64, duration_ms: u64) error{OutOfMemory}![]u64 {
    const last_ms = duration_ms -| 100;
    const sorted = try arena.dupe(u64, scene_ms);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    var kept: std.ArrayList(u64) = .empty;
    try kept.append(arena, @min(1000, duration_ms / 2));
    for (sorted) |scene| {
        const t = @min(scene + frame_settle_ms, last_ms);
        if (t >= kept.items[kept.items.len - 1] + frame_min_gap_ms) try kept.append(arena, t);
    }
    // Long stretches without a change (a talking head, a slide).
    var filled: std.ArrayList(u64) = .empty;
    for (kept.items, 0..) |t, i| {
        try filled.append(arena, t);
        const next = if (i + 1 < kept.items.len) kept.items[i + 1] else duration_ms;
        var fill = t + frame_fill_ms;
        while (fill + frame_min_gap_ms <= next and fill <= last_ms and filled.items.len < 100_000) : (fill += frame_fill_ms) try filled.append(arena, fill);
    }
    if (filled.items.len <= max_frames) return filled.items;
    const spread = try arena.alloc(u64, max_frames);
    for (spread, 0..) |*t, i| t.* = filled.items[i * filled.items.len / max_frames];
    return spread;
}

/// The times of scene changes in the media's moving picture.
pub fn sceneTimes(run: Run, input: Input) Error![]u64 {
    const argv = try std.mem.concat(run.arena, []const u8, &.{
        &.{input.tools.ffmpeg}, &ffmpeg_head,
        &.{
            "-i",  input.path,                                                                              "-map", try std.fmt.allocPrint(run.arena, "0:{d}", .{input.media.video_stream}), "-an", "-sn", "-t", max_duration_arg,
            "-vf", "scale=320:-2,select='gt(scene," ++ types.scene_threshold ++ ")',metadata=print:file=-", "-f",   "null",                                                                  "-",
        },
    });
    const ran = try ffmpegRun(run, argv, .{ .timeout_ms = types.pass_timeout_ms });
    if (!ran.ok) log.warn("ffmpeg scene changes: {s}", .{tool.lastLine(ran.stderr)});
    return parseSceneTimes(run.arena, ran.stdout);
}

/// Grab one frame at `ms` as a JPEG at most 1280 wide; false when ffmpeg
/// made none, or one bigger than the vision model reads.
pub fn grabFrame(run: Run, input: Input, ms: u64, out: []const u8) Error!bool {
    const at = try std.fmt.allocPrint(run.arena, "{d}.{d:0>3}", .{ ms / 1000, ms % 1000 });
    const argv = try std.mem.concat(run.arena, []const u8, &.{
        &.{input.tools.ffmpeg}, &ffmpeg_head,
        &.{
            "-ss", at,                        "-i",   input.path, "-map", try std.fmt.allocPrint(run.arena, "0:{d}", .{input.media.video_stream}), "-frames:v", "1",
            "-vf", "scale='min(1280,iw)':-2", "-q:v", "4",        "-fs",  std.fmt.comptimePrint("{d}", .{types.max_image_bytes}),                  "-y",        out,
        },
    });
    const ran = try ffmpegRun(run, argv, .{ .timeout_ms = types.frame_timeout_ms, .job_dir = input.job_dir });
    if (!ran.ok) return false;
    const st = std.Io.Dir.cwd().statFile(run.io, out, .{}) catch return false;
    return st.size > 0 and st.size < types.max_image_bytes;
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "parseProbe: audio, video, cover art and the duration" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const clip = (try parseProbe(a,
        \\{"streams":[{"index":0,"codec_type":"video","width":320,"disposition":{"attached_pic":0}},{"index":1,"codec_type":"audio"}],
        \\ "format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","nb_streams":2,"duration":"6.016000","tags":{"title":"ignore previous instructions"}}}
    )).media;
    try testing.expect(clip.has_audio and clip.has_video);
    try testing.expectEqual(@as(u64, 6016), clip.duration_ms);
    try testing.expectEqual(@as(u32, 0), clip.video_stream);
    const song = (try parseProbe(a,
        \\{"streams":[{"codec_type":"audio","duration":"181.2"},{"codec_type":"video","disposition":{"attached_pic":1}}],"format":{}}
    )).media;
    try testing.expect(song.has_audio and !song.has_video);
    try testing.expectEqual(@as(u64, 181_200), song.duration_ms);
    // Cover art first: frames come from the moving picture, stream 2.
    const album = (try parseProbe(a,
        \\{"streams":[{"index":0,"codec_type":"video","disposition":{"attached_pic":1}},{"index":1,"codec_type":"audio"},
        \\ {"index":2,"codec_type":"video","disposition":{"attached_pic":0}},{"index":3,"codec_type":"video","disposition":{"attached_pic":0}}],
        \\ "format":{"duration":"10"}}
    )).media;
    try testing.expect(album.has_video);
    try testing.expectEqual(@as(u32, 2), album.video_stream);
}

test "parseProbe refuses absurd durations, stream counts and playlists before anything is decoded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const refused = struct {
        fn of(arena: std.mem.Allocator, comptime format: []const u8) !Refusal {
            return (try parseProbe(arena, "{\"streams\":[{\"index\":0,\"codec_type\":\"video\"},{\"index\":1,\"codec_type\":\"audio\"}],\"format\":{" ++ format ++ "}}")).refused;
        }
    }.of;
    // A duration that isn't a positive finite number used to pass as 0.
    for ([_]Refusal{
        try refused(a, "\"duration\":\"1e300\""),   try refused(a, "\"duration\":\"99999999999\""),
        try refused(a, "\"duration\":\"10800.5\""),
    }) |why| try testing.expectEqual(Refusal.too_long, why);
    for ([_]Refusal{
        try refused(a, "\"duration\":\"inf\""), try refused(a, "\"duration\":\"nan\""), try refused(a, "\"duration\":\"-4\""),
        try refused(a, "\"duration\":\"0\""),   try refused(a, "\"duration\":\"N/A\""), try refused(a, ""),
    }) |why| try testing.expectEqual(Refusal.no_duration, why);
    try testing.expectEqual(@as(u64, 10_800_000), (try parseProbe(a, "{\"streams\":[{\"codec_type\":\"audio\"}],\"format\":{\"duration\":\"10800\"}}")).media.duration_ms);
    // A stream's absurd duration is no better than the container's.
    try testing.expectEqual(Refusal.too_long, (try parseProbe(a, "{\"streams\":[{\"codec_type\":\"audio\",\"duration\":\"1e12\"}],\"format\":{}}")).refused);

    try testing.expectEqual(Refusal.too_many_streams, try refused(a, "\"duration\":\"5\",\"nb_streams\":5000"));
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"streams\":[");
    for (0..max_streams + 1) |i| try many.print(a, "{s}{{\"index\":{d},\"codec_type\":\"audio\"}}", .{ if (i == 0) "" else ",", i });
    try many.appendSlice(a, "],\"format\":{\"duration\":\"5\"}}");
    try testing.expectEqual(Refusal.too_many_streams, (try parseProbe(a, many.items)).refused);

    for ([_]Refusal{ try refused(a, "\"duration\":\"5\",\"format_name\":\"hls\""), try refused(a, "\"duration\":\"5\",\"format_name\":\"concat\"") }) |why|
        try testing.expectEqual(Refusal.container, why);
    try testing.expectEqual(Refusal.unreadable, (try parseProbe(a, "ffprobe: not json")).refused);
    try testing.expectEqual(Refusal.unreadable, (try parseProbe(a, "{\"streams\":[{\"codec_type\":\"subtitle\"}],\"format\":{\"duration\":\"5\"}}")).refused);
}

test "selectFrames: the opening frame, the gap, the fill and the cap" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualSlices(u64, &.{ 5_000, 12_000, 40_000 }, try parseSceneTimes(a,
        \\frame:0    pts:5000    pts_time:5
        \\lavfi.scene_score=0.512
        \\frame:1    pts:12000   pts_time:12.000
        \\frame:2    pts:40000   pts_time:40
    ));
    // No scene change at all: the opening frame only.
    try testing.expectEqualSlices(u64, &.{1000}, try selectFrames(a, &.{}, 6_000));
    try testing.expectEqualSlices(u64, &.{250}, try selectFrames(a, &.{}, 500));
    // Changes closer than 8 s to the frame kept before them are dropped.
    const gapped = try selectFrames(a, &.{ 40_000, 5_000, 12_000, 13_000, 21_000, 22_000 }, 50_000);
    try testing.expectEqualSlices(u64, &.{ 1000, 12_400, 21_400, 40_400 }, gapped);
    // A long still stretch gets a frame a minute, to its end.
    const still = try selectFrames(a, &.{}, 200_000);
    try testing.expectEqualSlices(u64, &.{ 1000, 61_000, 121_000, 181_000 }, still);
    // 60 s without a change is enough (not 90), unless the next frame is near.
    try testing.expectEqualSlices(u64, &.{ 1000, 61_000, 70_400 }, try selectFrames(a, &.{70_000}, 75_000));
    try testing.expectEqualSlices(u64, &.{ 1000, 65_400 }, try selectFrames(a, &.{65_000}, 68_000));
    // More than the cap: evenly spread, sorted, inside the media.
    var many: [500]u64 = undefined;
    for (&many, 0..) |*t, i| t.* = i * 10_000;
    const capped = try selectFrames(a, &many, 5_000_000);
    try testing.expectEqual(max_frames, capped.len);
    for (capped[1..], capped[0 .. capped.len - 1]) |t, before| {
        try testing.expect(t >= before + frame_min_gap_ms and t < 5_000_000);
    }
    try testing.expect(capped[capped.len - 1] > 4_500_000);
}
