//! Research's video mode: the pipeline of one import. Acquire the media (a
//! download, or the user's file), read its facts, transcribe its speech in
//! bounded units and tell the speakers apart, describe sampled frames, and
//! hand the result to research_video_publish.zig. Each import works in its
//! own locked job folder, gone when the import ends.

const std = @import("std");
const types = @import("research_video_types.zig");
const tool = @import("research_video_tool.zig");
const ytdlp = @import("research_video_ytdlp.zig");
const ffmpeg = @import("research_video_media.zig");
const publishing = @import("research_video_publish.zig");
const wav = @import("wav.zig");
const meeting_store = @import("meeting_store.zig");

const Run = types.Run;
const Error = types.Error;
const Diag = types.Diag;
const Seg = types.Seg;
const Engines = types.Engines;
const Options = types.Options;
const Added = types.Added;
const TranscribeFn = types.TranscribeFn;
const sample_rate = types.sample_rate;
const max_frames = types.max_frames;
const max_turn_ms = types.max_turn_ms;
const Frames = publishing.Frames;
const Source = publishing.Source;
const Settings = publishing.Settings;

// ---- the transcript --------------------------------------------------------------------

/// One unit's segments moved onto the whole file's clock, each kept inside
/// its unit whatever the model timed it at; empty ones are dropped.
fn appendUnit(arena: std.mem.Allocator, segs: *std.ArrayList(Seg), unit: []const Seg, offset_ms: u64, unit_ms: u64) error{OutOfMemory}!void {
    for (unit) |seg| {
        const text = std.mem.trim(u8, seg.text, " \t\r\n");
        if (text.len == 0) continue;
        const start = @min(seg.start_ms, unit_ms);
        const end = @min(@max(seg.end_ms, start), unit_ms);
        try segs.append(arena, .{ .start_ms = start + offset_ms, .end_ms = end + offset_ms, .text = text });
    }
}

/// Transcribe the WAV in bounded units, each segment's times moved to the
/// whole file's. `language`-free: the engine detects it. A cancel is seen
/// between units, and inside one by the engine, which is given the flag.
pub fn transcribeAll(run: Run, wav_path: []const u8, transcribeFn: TranscribeFn) Error![]Seg {
    const io = run.io;
    const file = std.Io.Dir.cwd().openFile(io, wav_path, .{}) catch return run.fail(.failed, "The extracted audio couldn't be opened.");
    defer file.close(io);
    const info = wav.info(io, file) catch return run.fail(.failed, "The extracted audio isn't a WAV file.");
    if (info.rate != sample_rate) return run.fail(.failed, "The extracted audio isn't 16 kHz.");
    const total = info.frames();
    var segs: std.ArrayList(Seg) = .empty;
    var at: u64 = 0;
    run.opts.sink.emit(.{ .stage = .transcribing, .percent = 0 });
    // Each pass moves `at` on by at least one frame.
    while (at < total) {
        if (run.cancelled()) return run.stopped();
        const want = @min(types.unit_frames, total - at);
        const samples = wav.readChannel(io, run.gpa, file, info, .{ .from = at, .count = want }) catch return run.fail(.failed, "The extracted audio couldn't be read.");
        defer run.gpa.free(samples);
        const len = if (at + want < total)
            meeting_store.quietCut(samples, samples.len - @min(types.unit_search_frames, samples.len), sample_rate / 10)
        else
            samples.len;
        const part = samples[0..len];
        if (!meeting_store.silent(part)) {
            var why: []const u8 = "";
            const unit = transcribeFn(run.engines.ctx, run.arena, part, run.opts.cancel, &why) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A cancel that came while the model worked is a cancel,
                // whatever the model then said.
                error.EngineFailed => return if (run.cancelled())
                    run.stopped()
                else
                    run.fail(.failed, if (why.len > 0) why else "The speech model failed on this audio."),
            };
            try appendUnit(run.arena, &segs, unit, at * 1000 / sample_rate, @as(u64, part.len) * 1000 / sample_rate);
        }
        at += @max(len, 1);
        run.opts.sink.emit(.{ .stage = .transcribing, .percent = @as(u8, @intCast(@min(100, at * 100 / total))) });
    }
    std.mem.sort(Seg, segs.items, {}, struct {
        fn before(_: void, a: Seg, b: Seg) bool {
            return a.start_ms < b.start_ms;
        }
    }.before);
    return segs.items;
}

/// Whisper's segments as speaker turns: consecutive segments of one speaker
/// are joined until the turn would run past `max_ms`.
pub fn mergeTurns(arena: std.mem.Allocator, segs: []const Seg, max_ms: u64) error{OutOfMemory}![]Seg {
    var turns: std.ArrayList(Seg) = .empty;
    var text: std.ArrayList(u8) = .empty;
    for (segs) |seg| {
        const joins = turns.items.len > 0 and blk: {
            const open = turns.items[turns.items.len - 1];
            break :blk std.mem.eql(u8, open.speaker, seg.speaker) and seg.end_ms -| open.start_ms <= max_ms;
        };
        if (joins) {
            const open = &turns.items[turns.items.len - 1];
            try text.append(arena, ' ');
            try text.appendSlice(arena, seg.text);
            open.end_ms = @max(open.end_ms, seg.end_ms);
            open.text = text.items;
            continue;
        }
        // The turn before keeps its text: a new buffer for this one.
        text = .empty;
        try text.appendSlice(arena, seg.text);
        try turns.append(arena, .{ .start_ms = seg.start_ms, .end_ms = seg.end_ms, .speaker = seg.speaker, .text = text.items });
    }
    return turns.items;
}

/// The speech of the media as speaker turns; none (and why in `skipped`)
/// when there is no audio track, no speech model or no speech.
fn transcript(run: Run, input: ffmpeg.Input, skipped: *std.ArrayList([]const u8)) Error![]Seg {
    const arena = run.arena;
    const engines = run.engines;
    if (!input.media.has_audio) {
        try skipped.append(arena, "transcript: the media has no audio track");
        return &.{};
    }
    // The speech model is asked for here, where speech work starts: a
    // video without one still gets its frames.
    const transcribeFn = engines.transcribeFn orelse {
        try skipped.append(arena, try std.fmt.allocPrint(arena, "transcript: {s}", .{engines.no_speech_reason}));
        return &.{};
    };
    const wav_path = try std.fs.path.join(arena, &.{ input.job_dir, "audio.wav" });
    run.opts.sink.emit(.{ .stage = .transcribing, .percent = 0 });
    try ffmpeg.extractAudio(run, input, wav_path);
    const segs = try transcribeAll(run, wav_path, transcribeFn);
    if (segs.len == 0) {
        try skipped.append(arena, "transcript: no speech was found");
        return segs;
    }
    run.opts.sink.emit(.{ .stage = .diarizing });
    if (engines.diarizeFn) |diarize| {
        var why: []const u8 = "";
        diarize(engines.ctx, arena, wav_path, segs, &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EngineFailed => try skipped.append(arena, try std.fmt.allocPrint(arena, "speakers: {s}", .{if (why.len > 0) why else "the speaker model failed"})),
        };
        if (run.cancelled()) return run.stopped();
    } else try skipped.append(arena, "speakers: not told apart on this platform");
    return mergeTurns(arena, segs, max_turn_ms);
}

// ---- frames ----------------------------------------------------------------------------

/// How the frames of one import went.
const FrameCount = struct { missed: usize = 0, refused: usize = 0, why_refused: []const u8 = "" };

/// Sample the video's frames and describe each with the vision model. The
/// JPEGs stay in the job's `frames` folder until the revision is published.
fn describeFrames(run: Run, input: ffmpeg.Input, title: []const u8) Error!Frames {
    const io = run.io;
    const arena = run.arena;
    const describe = run.engines.describeFn orelse return .{ .skipped = try arena.dupe([]const u8, &.{run.engines.no_vision_reason}) };
    const times = try ffmpeg.selectFrames(arena, try ffmpeg.sceneTimes(run, input), input.media.duration_ms);
    std.debug.assert(times.len <= max_frames);
    const dir = try std.fs.path.join(arena, &.{ input.job_dir, publishing.staged_frames });
    std.Io.Dir.cwd().createDirPath(io, dir) catch return run.fail(.failed, "The import's working folder couldn't be written.");
    var described: std.ArrayList(publishing.Frame) = .empty;
    var count: FrameCount = .{};
    const hint = try std.fmt.allocPrint(arena, "a frame of the video \"{s}\"", .{title});
    for (times, 0..) |ms, i| {
        if (run.cancelled()) return run.stopped();
        run.opts.sink.emit(.{ .stage = .describing, .index = i + 1, .total = times.len });
        const staged = try std.fmt.allocPrint(arena, "{s}{c}{d}.jpg", .{ dir, std.fs.path.sep, ms });
        const jpeg = if (try ffmpeg.grabFrame(run, input, ms, staged))
            std.Io.Dir.cwd().readFileAlloc(io, staged, arena, .limited(types.max_image_bytes)) catch null
        else
            null;
        const picture = jpeg orelse {
            count.missed += 1;
            std.Io.Dir.cwd().deleteFile(io, staged) catch {};
            continue;
        };
        var why: []const u8 = "";
        const text = describe(run.engines.ctx, arena, picture, hint, &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EngineFailed => {
                // A cancel that came while the model worked is a cancel.
                if (run.cancelled()) return run.stopped();
                count.refused += 1;
                count.why_refused = if (why.len > 0) why else "the vision model failed";
                std.Io.Dir.cwd().deleteFile(io, staged) catch {};
                // Nothing described yet: the model isn't there, don't try 40 times.
                if (described.items.len == 0) break;
                continue;
            },
        };
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(picture, &digest, .{});
        try described.append(arena, .{ .ms = ms, .text = text, .sha = std.fmt.bytesToHex(digest, .lower) });
    }
    return .{ .described = described.items, .sampled = times.len, .skipped = try framesSkipped(arena, count, times.len, described.items.len) };
}

/// Why frames are missing, for the import's record.
fn framesSkipped(arena: std.mem.Allocator, count: FrameCount, sampled: usize, described: usize) error{OutOfMemory}![]const []const u8 {
    var skipped: std.ArrayList([]const u8) = .empty;
    if (count.missed > 0) try skipped.append(arena, try std.fmt.allocPrint(arena, "frames: ffmpeg couldn't take {d} of {d}", .{ count.missed, sampled }));
    if (count.refused > 0) try skipped.append(arena, try std.fmt.allocPrint(arena, "frames: {s} ({d} of {d} not described)", .{ count.why_refused, sampled - count.missed - described, sampled }));
    return skipped.items;
}

// ---- job folders -----------------------------------------------------------------------

/// One import's working folder, `<research dir>/jobs/<id>`, owned through
/// the lock on its `lock` file for as long as the import runs. The lock
/// goes with the process, however it ends, so a later GhostPen can tell an
/// abandoned folder from a running one on any platform.
const Job = struct {
    dir: []const u8,
    /// 16 random hex digits: also the name of the revision's media folder.
    id: []const u8,
    lock: std.Io.File,

    /// Delete the folder and give up its lock.
    pub fn end(job: Job, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, job.dir) catch {};
        job.lock.close(io);
    }
};

const lock_name = "lock";
/// A job folder with no lock file yet is being made; one this old was left
/// half made.
const unlocked_grace_s: i64 = 60 * 60;

/// Delete the job folders nobody owns any more (a crash, a kill, a power
/// cut): their partial downloads, audio and staged frames go with them.
/// Called when GhostPen starts and before each import.
pub fn sweepJobs(io: std.Io, arena: std.mem.Allocator, research_dir: []const u8) void {
    const jobs_dir = std.fs.path.join(arena, &.{ research_dir, "jobs" }) catch return;
    var dir = std.Io.Dir.cwd().openDir(io, jobs_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var stale: std.ArrayList([]const u8) = .empty;
    var n: usize = 0;
    while (n < 1000) : (n += 1) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .directory) continue;
        const lock_path = std.fs.path.join(arena, &.{ entry.name, lock_name }) catch return;
        if (dir.openFile(io, lock_path, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true })) |lock| {
            // Nobody holds it: whoever made this folder is gone.
            lock.close(io);
        } else |err| switch (err) {
            // Held: an import is running in it.
            error.WouldBlock => continue,
            error.FileNotFound => {
                const st = dir.statFile(io, entry.name, .{}) catch continue;
                const age_s = @divTrunc(std.Io.Clock.real.now(io).nanoseconds - st.mtime.nanoseconds, std.time.ns_per_s);
                if (age_s < unlocked_grace_s) continue;
            },
            else => continue,
        }
        stale.append(arena, arena.dupe(u8, entry.name) catch return) catch return;
    }
    for (stale.items) |name| dir.deleteTree(io, name) catch {};
}

/// A new folder for one import, locked for as long as it runs.
pub fn createJob(run: Run, research_dir: []const u8) Error!Job {
    const io = run.io;
    const arena = run.arena;
    sweepJobs(io, arena, research_dir);
    var random: [8]u8 = undefined;
    io.random(&random);
    const id = try arena.dupe(u8, &std.fmt.bytesToHex(random, .lower));
    const dir = try std.fs.path.join(arena, &.{ research_dir, "jobs", id });
    std.Io.Dir.cwd().createDirPath(io, dir) catch return run.fail(.failed, "The import's working folder couldn't be created.");
    const lock_path = try std.fs.path.join(arena, &.{ dir, lock_name });
    const lock = std.Io.Dir.cwd().createFile(io, lock_path, .{ .read = true, .lock = .exclusive, .lock_nonblocking = true }) catch {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        return run.fail(.failed, "The import's working folder couldn't be locked.");
    };
    return .{ .dir = dir, .id = id, .lock = lock };
}

// ---- the import ------------------------------------------------------------------------

/// Where a download goes and what makes it.
const Fetch = struct { id: ytdlp.VideoId, tools: ffmpeg.Ffmpeg, job_dir: []const u8, ytdlp_path: []const u8 };

fn acquireYoutube(run: Run, fetch: Fetch) Error!Source {
    const io = run.io;
    const arena = run.arena;
    const opts = run.opts;
    const helper = try ytdlp.checkYtDlp(io, arena, opts.env, fetch.ytdlp_path, opts.cancel);
    if (run.cancelled()) return run.stopped();
    switch (helper.state) {
        .ok => {},
        .missing => return run.failFmt(.helper_missing, "{s} Install yt-dlp, or download the video yourself and attach the file.", .{helper.message}),
        .outdated => return run.fail(.helper_outdated, helper.message),
    }
    const got = try ytdlp.download(run, .{
        .ytdlp = helper.path,
        .caps = helper.caps,
        .id = fetch.id,
        .job_dir = fetch.job_dir,
        .ffmpeg = fetch.tools.ffmpeg,
        .js = try ytdlp.findJsRuntime(io, arena, opts.env),
    });
    const url = try ytdlp.youtubeUrl(arena, fetch.id);
    return .{
        .youtube = true,
        .media_path = got.media,
        .submitted = url,
        .canonical = url,
        .title = got.info.title,
        .video_id = try arena.dupe(u8, &got.info.id),
        .uploader = got.info.uploader,
        .upload_date = got.info.upload_date,
        .license = got.info.license,
        .ytdlp_version = helper.version,
    };
}

fn acquireFile(run: Run, input: []const u8) Error!Source {
    const io = run.io;
    const arena = run.arena;
    const given = std.mem.trim(u8, input, " \t\r\n");
    const path = if (std.mem.startsWith(u8, given, "file://")) given["file://".len..] else given;
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return run.fail(.bad_input, "Give a YouTube video link or a media file.");
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch
        return run.failFmt(.bad_input, "There is no file at {s}.", .{path});
    const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch return run.fail(.bad_input, "That file can't be read.");
    if (st.kind != .file) return run.fail(.bad_input, "That path isn't a file.");
    return .{
        .youtube = false,
        .media_path = real,
        .submitted = try arena.dupe(u8, path),
        .canonical = try std.fmt.allocPrint(arena, "file://{s}", .{real}),
        .title = try ytdlp.cleanText(arena, std.fs.path.stem(real), types.max_title_bytes),
    };
}

/// Import one video or audio source into `opts.collection` of the library
/// at `opts.db_path`: acquire, probe, transcribe, diarize, describe frames,
/// publish. The job folder (and with it a download, unless `keep_media` is
/// set) is gone when this returns, however it returns.
pub fn addVideo(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, engines: Engines, opts: Options, diag: *Diag) Error!Added {
    const run: Run = .{ .io = io, .gpa = gpa, .arena = arena, .engines = engines, .opts = opts, .diag = diag };
    const input = std.mem.trim(u8, opts.input, " \t\r\n");
    const video_id = ytdlp.youtubeId(input);
    if (video_id == null and ytdlp.isLink(input) and !std.mem.startsWith(u8, input, "file://"))
        return run.fail(.bad_input, "Video mode takes a YouTube video link (not a playlist or a channel) or a local media file.");
    const research_dir = std.fs.path.dirname(opts.db_path) orelse return run.fail(.failed, "The research library has no folder.");
    const settings = blk: {
        const db = try publishing.openStore(run);
        defer db.close();
        break :blk publishing.loadSettings(db, arena) catch Settings{};
    };
    const tools = (try ffmpeg.findFfmpeg(io, arena, opts.env)) orelse
        return run.fail(.ffmpeg_missing, "ffmpeg and ffprobe aren't installed: install ffmpeg, then import again.");
    const job = try createJob(run, research_dir);
    defer job.end(io);

    const source = if (video_id) |id|
        try acquireYoutube(run, .{ .id = id, .tools = tools, .job_dir = job.dir, .ytdlp_path = settings.ytdlp_path })
    else
        try acquireFile(run, input);
    if (run.cancelled()) return run.stopped();
    opts.sink.emit(.{ .stage = .probing });
    const media = try ffmpeg.probe(run, tools, source.media_path);
    const work: ffmpeg.Input = .{ .tools = tools, .path = source.media_path, .media = media, .job_dir = job.dir };

    var skipped: std.ArrayList([]const u8) = .empty;
    const turns = try transcript(run, work, &skipped);
    var frames: Frames = .{};
    if (!media.has_video) {
        try skipped.append(arena, "frames: the media has no video track");
    } else if (!opts.describe_frames) {
        try skipped.append(arena, "frames: describing frames was turned off");
    } else {
        frames = try describeFrames(run, work, source.title);
        try skipped.appendSlice(arena, frames.skipped);
    }
    if (turns.len == 0 and frames.described.len == 0)
        return run.failFmt(.failed, "Nothing to index: no speech was transcribed and no frames were described ({s}).", .{try std.mem.join(arena, "; ", skipped.items)});
    return publishing.publish(run, .{
        .research_dir = research_dir,
        .job_dir = job.dir,
        .job_id = job.id,
        .source = source,
        .duration_ms = media.duration_ms,
        .turns = turns,
        .frames = frames,
        .settings = settings,
        .skipped = &skipped,
    });
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "mergeTurns: one speaker's segments join until 30 s; a new speaker starts a turn" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const segs = [_]Seg{
        .{ .start_ms = 0, .end_ms = 4_000, .speaker = "Speaker 1", .text = "Hello." },
        .{ .start_ms = 4_000, .end_ms = 9_000, .speaker = "Speaker 1", .text = "Welcome back." },
        .{ .start_ms = 9_000, .end_ms = 12_000, .speaker = "Speaker 2", .text = "Thanks." },
        .{ .start_ms = 12_000, .end_ms = 30_000, .speaker = "Speaker 1", .text = "One." },
        .{ .start_ms = 30_000, .end_ms = 41_000, .speaker = "Speaker 1", .text = "Two." },
        .{ .start_ms = 41_000, .end_ms = 45_000, .speaker = "Speaker 1", .text = "Three." },
    };
    const turns = try mergeTurns(a, &segs, max_turn_ms);
    try testing.expectEqual(@as(usize, 4), turns.len);
    try testing.expectEqualStrings("Hello. Welcome back.", turns[0].text);
    try testing.expectEqual(@as(u64, 9_000), turns[0].end_ms);
    try testing.expectEqualStrings("Speaker 2", turns[1].speaker);
    try testing.expectEqualStrings("One. Two.", turns[2].text);
    try testing.expectEqual(@as(u64, 41_000), turns[2].end_ms);
    // "Three." would make the turn 33 s long.
    try testing.expectEqualStrings("Three.", turns[3].text);
    try testing.expectEqual(@as(u64, 41_000), turns[3].start_ms);
    for (turns) |turn| try testing.expect(turn.end_ms - turn.start_ms <= max_turn_ms);
    try testing.expectEqual(@as(usize, 0), (try mergeTurns(a, &.{}, max_turn_ms)).len);
}
