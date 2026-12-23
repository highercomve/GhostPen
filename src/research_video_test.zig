//! Research's video mode, end to end: the pipeline of src/research_video.zig
//! on real clips (made with ffmpeg when it is installed), stub downloaders
//! and fake models.

const std = @import("std");
const builtin = @import("builtin");
const store = @import("research_store.zig");
const video = @import("research_video.zig");
const types = @import("research_video_types.zig");
const tool = @import("research_video_tool.zig");
const ytdlp = @import("research_video_ytdlp.zig");
const ffmpeg = @import("research_video_media.zig");
const pipeline = @import("research_video_pipeline.zig");
const publishing = @import("research_video_publish.zig");

const testing = std.testing;
const Ffmpeg = ffmpeg.Ffmpeg;
const findFfmpeg = ffmpeg.findFfmpeg;
const runTool = tool.runTool;
const youtubeId = ytdlp.youtubeId;
const download = ytdlp.download;
const addVideo = pipeline.addVideo;
const sweepJobs = pipeline.sweepJobs;
const transcribeAll = pipeline.transcribeAll;
const mediaPath = publishing.mediaPath;
const frameMedia = publishing.frameMedia;
const media_root = publishing.media_root;
const Engines = types.Engines;
const EngineError = types.EngineError;
const Options = types.Options;
const Diag = types.Diag;
const Seg = types.Seg;
const sample_rate = types.sample_rate;

const Failure = types.Failure;
const Event = types.Event;
const Stage = types.Stage;
const Meta = publishing.Meta;
const mergeTurns = pipeline.mergeTurns;
const max_turn_ms = types.max_turn_ms;

/// One download with no models around it.
fn downloadWith(a: std.mem.Allocator, d: ytdlp.Download, opts: Options, diag: *Diag) types.Error!ytdlp.Downloaded {
    return download(testRun(a, .{ .transcribeFn = null }, opts, diag), d);
}

/// A run for the tests that call one step of the pipeline.
fn testRun(a: std.mem.Allocator, engines: Engines, opts: Options, diag: *Diag) types.Run {
    return .{ .io = testing.io, .gpa = testing.allocator, .arena = a, .engines = engines, .opts = opts, .diag = diag };
}

fn testDir(a: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    return tmp.dir.realPathFileAlloc(testing.io, ".", a);
}

/// A 6 s test clip at `path`: `picture` (a lavfi source), with a 440 Hz
/// tone when `tone`. ffmpeg is here, so a clip it can't make is a failure,
/// not a skip.
fn makeClip(a: std.mem.Allocator, tools: Ffmpeg, path: []const u8, picture: ?[]const u8, tone: bool) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error" });
    if (picture) |source| try argv.appendSlice(a, &.{ "-f", "lavfi", "-i", source });
    if (tone) try argv.appendSlice(a, &.{ "-f", "lavfi", "-i", "sine=frequency=440:duration=6" });
    if (picture != null) try argv.appendSlice(a, &.{ "-c:v", "mpeg4" });
    if (tone) try argv.appendSlice(a, &.{ "-c:a", "aac" });
    try argv.appendSlice(a, &.{ "-shortest", "-y", path });
    const made = try runTool(testing.io, a, argv.items, null, .{ .timeout_ms = 60_000 }, null);
    if (!made.ok) std.debug.print("ffmpeg couldn't make {s}: {s}\n", .{ path, made.stderr });
    try testing.expect(made.ok);
}

/// How many entries the folder at `path` has (0 when it isn't there).
fn countEntries(a: std.mem.Allocator, path: []const u8) !usize {
    _ = a;
    var dir = std.Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |_| n += 1;
    return n;
}

/// ffmpeg, a tmp folder and a library in it, for the pipeline tests.
const Rig = struct {
    env: std.process.Environ.Map,
    tools: Ffmpeg,
    root: []const u8,
    research: []const u8,
    db_path: [:0]const u8,

    fn init(a: std.mem.Allocator, tmp: *std.testing.TmpDir) !?Rig {
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", std.mem.span(std.c.getenv("PATH") orelse return null));
        const tools = (try findFfmpeg(testing.io, a, &env)) orelse return null;
        const root = try testDir(a, tmp);
        return .{
            .env = env,
            .tools = tools,
            .root = root,
            .research = try std.fs.path.join(a, &.{ root, "Research" }),
            .db_path = try std.fs.path.joinZ(a, &.{ root, "Research", "research.db" }),
        };
    }

    /// The media of the frames of `revision`, in order.
    fn frameMedia(rig: Rig, a: std.mem.Allocator, revision: i64) ![]const []const u8 {
        const db = try store.Store.open(rig.db_path, null);
        defer db.close();
        const q = try db.db.prepare("SELECT media FROM evidence WHERE revision_id = ?1 AND kind = 'frame' ORDER BY ordinal");
        defer q.finalize();
        try q.bindInt(1, revision);
        var out: std.ArrayList([]const u8) = .empty;
        while (try q.step()) try out.append(a, try a.dupe(u8, q.columnText(0)));
        return out.items;
    }

    fn frameBytes(rig: Rig, a: std.mem.Allocator, media: []const u8) ![]const u8 {
        const path = (try mediaPath(a, rig.research, media)) orelse return error.TestUnexpectedResult;
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(types.max_frame_bytes));
    }

    fn currentRevision(rig: Rig, source_id: i64) !i64 {
        const db = try store.Store.open(rig.db_path, null);
        defer db.close();
        const q = try db.db.prepare("SELECT current_revision_id FROM sources WHERE id = ?1");
        defer q.finalize();
        try q.bindInt(1, source_id);
        try testing.expect(try q.step());
        return q.columnInt(0);
    }
};

const TestClock = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    watch: []const u8,

    /// Cancel once the stub has written its partial file.
    fn run(self: *TestClock) void {
        var n: usize = 0;
        while (n < 200) : (n += 1) {
            if (std.Io.Dir.cwd().access(testing.io, self.watch, .{})) break else |_| {}
            testing.io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
        self.cancel.store(true, .release);
    }
};

test "a cancelled download: yt-dlp and what it started are killed, the .part files deleted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testDir(a, &tmp);
    const job = try std.fs.path.join(a, &.{ root, "job" });
    try std.Io.Dir.cwd().createDirPath(testing.io, job);
    // A stand-in yt-dlp: writes a partial file where --paths says, then hangs.
    const stub = try std.fs.path.join(a, &.{ root, "yt-dlp" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "yt-dlp", .data =
        \\#!/bin/sh
        \\while [ $# -gt 0 ]; do [ "$1" = "--paths" ] && dir="$2"; shift; done
        \\: > "$dir/dQw4w9WgXcQ.f399.mp4.part"
        \\: > "$dir/dQw4w9WgXcQ.info.json"
        \\echo "GHOSTPEN_PROGRESS 10 100 NA"
        \\sleep 60 &
        \\wait
    , .flags = .{ .permissions = .executable_file } });
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");

    const part = try std.fs.path.join(a, &.{ job, "dQw4w9WgXcQ.f399.mp4.part" });
    var clock: TestClock = .{ .watch = part };
    const timer = try std.Thread.spawn(.{}, TestClock.run, .{&clock});
    const Seen = struct {
        var percent: ?u8 = null;
        fn emit(_: ?*anyopaque, event: Event) void {
            if (event.percent) |p| if (p > 0) {
                percent = p;
            };
        }
    };
    var diag: Diag = .{};
    const began = std.Io.Clock.awake.now(testing.io);
    const got = downloadWith(a, .{ .ytdlp = stub, .id = youtubeId("https://youtu.be/dQw4w9WgXcQ").?, .job_dir = job }, .{
        .db_path = "",
        .input = "",
        .env = &env,
        .cancel = &clock.cancel,
        .sink = .{ .emitFn = Seen.emit },
    }, &diag);
    timer.join();
    try testing.expectError(error.VideoFailed, got);
    try testing.expectEqual(Failure.cancelled, diag.failure);
    try testing.expectEqual(@as(?u8, 10), Seen.percent);
    // Killed, not waited for: the stub's `sleep 60` didn't hold the pipes open.
    try testing.expect(began.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 20_000);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, part, .{}));
    try std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ job, "dQw4w9WgXcQ.info.json" }), .{});
}

const Fakes = struct {
    units: usize = 0,
    frames: usize = 0,

    fn transcribe(ctx: ?*anyopaque, arena: std.mem.Allocator, samples: []const f32, _: types.Cancel, _: *[]const u8) EngineError![]Seg {
        const self: *Fakes = @ptrCast(@alignCast(ctx.?));
        self.units += 1;
        std.debug.assert(samples.len > sample_rate);
        return arena.dupe(Seg, &.{
            .{ .start_ms = 500, .end_ms = 2_000, .text = " A steady tone plays. " },
            .{ .start_ms = 2_000, .end_ms = 3_500, .text = "It is four hundred forty hertz." },
            .{ .start_ms = 3_500, .end_ms = 5_500, .text = "Color bars fill the picture." },
        });
    }

    fn diarize(_: ?*anyopaque, _: std.mem.Allocator, wav_path: []const u8, segs: []Seg, _: *[]const u8) EngineError!void {
        std.debug.assert(std.mem.endsWith(u8, wav_path, "audio.wav"));
        for (segs, 0..) |*seg, i| seg.speaker = if (i < 2) "Speaker 1" else "Speaker 2";
    }

    fn describe(ctx: ?*anyopaque, _: std.mem.Allocator, jpeg: []const u8, hint: []const u8, _: *[]const u8) EngineError![]const u8 {
        const self: *Fakes = @ptrCast(@alignCast(ctx.?));
        self.frames += 1;
        // A real JPEG, and the title as the hint.
        std.debug.assert(std.mem.startsWith(u8, jpeg, "\xff\xd8\xff"));
        std.debug.assert(std.mem.indexOf(u8, hint, "bars") != null);
        return "Vertical color bars of a television test pattern.";
    }

    fn engines(self: *Fakes) Engines {
        return .{ .ctx = self, .transcribeFn = transcribe, .diarizeFn = diarize, .describeFn = describe, .whisper_model = "fake-whisper", .vision_model = "fake-vision" };
    }
};

test "a local clip end to end: transcript turns and a described frame in one revision (needs ffmpeg)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", std.mem.span(std.c.getenv("PATH") orelse return error.SkipZigTest));
    const tools = (try findFfmpeg(testing.io, a, &env)) orelse return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testDir(a, &tmp);
    const clip = try std.fs.path.join(a, &.{ root, "bars.mp4" });
    try makeClip(a, tools, clip, "smptebars=duration=6:size=320x240:rate=10", true);

    const db_path = try std.fs.path.joinZ(a, &.{ root, "Research", "research.db" });
    var fakes: Fakes = .{};
    const Stages = struct {
        var seen: std.EnumSet(Stage) = .initEmpty();
        fn emit(_: ?*anyopaque, event: Event) void {
            seen.insert(event.stage);
        }
    };
    var diag: Diag = .{};
    const added = addVideo(testing.io, testing.allocator, a, fakes.engines(), .{
        .db_path = db_path,
        .input = clip,
        .collection = "Clips",
        .env = &env,
        .sink = .{ .emitFn = Stages.emit },
    }, &diag) catch |err| {
        std.debug.print("import failed: {s}: {s}\n", .{ @tagName(diag.failure), diag.message });
        return err;
    };
    try testing.expect(added.published.new_revision);
    try testing.expectEqualStrings("bars", added.title);
    try testing.expectEqual(@as(usize, 1), fakes.units);
    try testing.expectEqual(@as(usize, 2), added.transcript_blocks);
    try testing.expectEqual(@as(usize, 1), added.frames_described);
    try testing.expectEqual(@as(usize, 3), added.published.evidence_count);
    try testing.expectEqual(@as(usize, 0), added.skipped.len);
    for ([_]Stage{ .probing, .transcribing, .diarizing, .describing, .publishing }) |stage| try testing.expect(Stages.seen.contains(stage));
    try testing.expect(!Stages.seen.contains(.acquiring));

    const db = try store.Store.open(db_path, null);
    defer db.close();
    const rows = try db.db.prepare("SELECT kind, provenance, start_ms, end_ms, speaker, media, text FROM evidence WHERE revision_id = ?1 ORDER BY ordinal");
    defer rows.finalize();
    try rows.bindInt(1, added.published.revision_id);
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("transcript", rows.columnText(0));
    try testing.expectEqualStrings("automated", rows.columnText(1));
    try testing.expectEqual(@as(i64, 500), rows.columnInt(2));
    try testing.expectEqual(@as(i64, 3_500), rows.columnInt(3));
    try testing.expectEqualStrings("Speaker 1", rows.columnText(4));
    try testing.expectEqualStrings("A steady tone plays. It is four hundred forty hertz.", rows.columnText(6));
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("frame", rows.columnText(0));
    try testing.expectEqualStrings("generated", rows.columnText(1));
    try testing.expectEqual(@as(i64, 1_000), rows.columnInt(2));
    try testing.expect(rows.columnIsNull(3));
    // The frame's media is a name inside the research folder; its file is there.
    const frame_media = try a.dupe(u8, rows.columnText(5));
    try testing.expect(std.mem.startsWith(u8, frame_media, "media/") and std.mem.endsWith(u8, frame_media, "/1000.jpg"));
    try testing.expect(!std.fs.path.isAbsolute(frame_media));
    const frame_file = (try mediaPath(a, try std.fs.path.join(a, &.{ root, "Research" }), frame_media)).?;
    try testing.expect((try std.Io.Dir.cwd().statFile(testing.io, frame_file, .{})).size > 0);
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("Speaker 2", rows.columnText(4));
    try testing.expect(!try rows.step());

    const meta_q = try db.db.prepare("SELECT r.meta, s.canonical_url FROM revisions r JOIN sources s ON s.id = r.source_id WHERE r.id = ?1");
    defer meta_q.finalize();
    try meta_q.bindInt(1, added.published.revision_id);
    try testing.expect(try meta_q.step());
    const meta = try std.json.parseFromSliceLeaky(Meta, a, try a.dupe(u8, meta_q.columnText(0)), .{});
    try testing.expectEqualStrings("file", meta.source);
    try testing.expectEqualStrings("fake-whisper", meta.whisper_model);
    try testing.expectEqualStrings("fake-vision", meta.vision_model);
    try testing.expectEqual(@as(usize, 1), meta.frames_described);
    try testing.expect(meta.duration_ms >= 5_900 and meta.duration_ms <= 6_200);
    try testing.expect(std.mem.startsWith(u8, meta_q.columnText(1), "file:///"));

    // The user's file stays; the job folder (the WAV, the staged frames) is gone.
    try std.Io.Dir.cwd().access(testing.io, clip, .{});
    try testing.expectEqual(@as(usize, 0), try countEntries(a, try std.fs.path.join(a, &.{ root, "Research", "jobs" })));

    // No vision model: a transcript-only import, with the reason recorded.
    var plain = fakes.engines();
    plain.describeFn = null;
    plain.no_vision_reason = "frames: no vision model is selected in Research settings";
    const again = try addVideo(testing.io, testing.allocator, a, plain, .{ .db_path = db_path, .input = clip, .collection = "Clips", .env = &env }, &diag);
    try testing.expect(again.published.new_revision);
    try testing.expectEqual(@as(usize, 0), again.frames_described);
    try testing.expectEqual(@as(usize, 1), again.skipped.len);
    try testing.expect(std.mem.indexOf(u8, again.skipped[0], "no vision model") != null);
}

test "addVideo refuses links that aren't a YouTube video before anything runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env = std.process.Environ.Map.init(a);
    var fakes: Fakes = .{};
    for ([_][]const u8{ "https://example.com/video.mp4", "https://www.youtube.com/playlist?list=PL123", "ftp://youtu.be/dQw4w9WgXcQ" }) |input| {
        var diag: Diag = .{};
        try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = "/nonexistent/research.db", .input = input, .env = &env }, &diag));
        try testing.expectEqual(Failure.bad_input, diag.failure);
    }
    try testing.expectEqual(@as(usize, 0), fakes.units);
}

test "frames follow the shots, are saved small, and a shot that comes back is not described again (needs ffmpeg)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    const clip = try std.fs.path.join(a, &.{ rig.root, "bars.mp4" });
    const made = try tool.runTool(testing.io, a, &.{
        rig.tools.ffmpeg,  "-nostdin",       "-loglevel", "error",
        "-f",              "lavfi",          "-i",        "smptebars=duration=8:size=1280x720:rate=5",
        "-f",              "lavfi",          "-i",        "rgbtestsrc=duration=8:size=1280x720:rate=5",
        "-f",              "lavfi",          "-i",        "smptebars=duration=8:size=1280x720:rate=5",
        "-filter_complex", "concat=n=3:v=1", "-pix_fmt",  "yuv420p",
        clip,
    }, null, .{ .timeout_ms = 60_000 }, null);
    try testing.expect(made.ok);
    var fakes: Fakes = .{};
    var diag: Diag = .{};
    const added = try addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = rig.db_path, .input = clip, .env = &rig.env }, &diag);
    // Bars, the other picture at its cut; the bars again are skipped.
    try testing.expectEqual(@as(usize, 2), added.frames_described);
    const media = try rig.frameMedia(a, added.published.revision_id);
    try testing.expectEqual(@as(usize, 2), media.len);
    try testing.expect(std.mem.endsWith(u8, media[0], "/1000.jpg"));
    try testing.expect(std.mem.endsWith(u8, media[1], "/8400.jpg"));
    const size = @import("research_vision.zig").dimensions(try rig.frameBytes(a, media[0]), "image/jpeg").?;
    try testing.expectEqual(@as(u32, 768), size.width);
    try testing.expectEqual(@as(u32, 432), size.height);
    // The skipped frame left no file behind.
    const folder = std.fs.path.dirname((try mediaPath(a, rig.research, media[0])).?).?;
    var dir = try std.Io.Dir.cwd().openDir(testing.io, folder, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |_| files += 1;
    try testing.expectEqual(@as(usize, 2), files);
}

test "describing again rewrites the frames' texts and keeps the transcript and the pictures (needs ffmpeg)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    const clip = try std.fs.path.join(a, &.{ rig.root, "bars.mp4" });
    try makeClip(a, rig.tools, clip, "smptebars=duration=6:size=320x240:rate=10", true);
    var fakes: Fakes = .{};
    var diag: Diag = .{};
    const opts: types.Options = .{ .db_path = rig.db_path, .input = clip, .collection = "Clips", .env = &rig.env };
    const first = try addVideo(testing.io, testing.allocator, a, fakes.engines(), opts, &diag);
    const source = first.published.source_id;
    const media = try rig.frameMedia(a, first.published.revision_id);
    // The clip itself isn't needed any more.
    try std.Io.Dir.cwd().deleteFile(testing.io, clip);

    const Other = struct {
        fn describe(_: ?*anyopaque, _: std.mem.Allocator, jpeg: []const u8, _: []const u8, _: *[]const u8) EngineError![]const u8 {
            std.debug.assert(std.mem.startsWith(u8, jpeg, "\xff\xd8\xff"));
            return "Seven coloured stripes.";
        }
        fn fail(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, why: *[]const u8) EngineError![]const u8 {
            why.* = "no answer";
            return error.EngineFailed;
        }
    };
    var reword = opts;
    reword.again = .{ .source_id = source, .descriptions = true };
    var gone = opts;
    gone.again = .{ .source_id = 999, .descriptions = true };
    // A model that fails changes nothing and deletes nothing.
    var engines = fakes.engines();
    engines.describeFn = Other.fail;
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, engines, reword, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message, "no answer") != null);
    try testing.expectEqual(first.published.revision_id, try rig.currentRevision(source));
    _ = try rig.frameBytes(a, media[0]);

    engines.describeFn = Other.describe;
    engines.vision_model = "other-vision";
    const units = fakes.units;
    const again = try addVideo(testing.io, testing.allocator, a, engines, reword, &diag);
    try testing.expectEqual(units, fakes.units);
    try testing.expect(again.published.new_revision);
    try testing.expectEqual(source, again.published.source_id);
    try testing.expectEqual(first.published.collection_id, again.published.collection_id);
    try testing.expectEqual(again.published.revision_id, try rig.currentRevision(source));
    // The same pictures, where they were.
    const same = try rig.frameMedia(a, again.published.revision_id);
    try testing.expectEqualStrings(media[0], same[0]);
    _ = try rig.frameBytes(a, same[0]);
    {
        const lib = try store.Store.open(rig.db_path, null);
        defer lib.close();
        const scope = try lib.everything(a);
        try testing.expectEqual(@as(usize, 1), (try lib.search(a, scope, "stripes", 5)).len);
        try testing.expectEqual(@as(usize, 0), (try lib.search(a, scope, "television", 5)).len);
        const q = try lib.db.prepare(
            \\SELECT (SELECT count(*) FROM evidence n JOIN evidence o ON o.revision_id = ?1 AND o.ordinal = n.ordinal
            \\        WHERE n.revision_id = ?2 AND n.kind = 'transcript' AND n.text = o.text AND n.speaker = o.speaker
            \\          AND n.start_ms = o.start_ms AND n.end_ms = o.end_ms),
            \\       (SELECT content_sha256 FROM revisions WHERE id = ?1) = (SELECT content_sha256 FROM revisions WHERE id = ?2),
            \\       (SELECT json_extract(meta, '$.vision_model') FROM revisions WHERE id = ?2)
        );
        defer q.finalize();
        try q.bindInt(1, first.published.revision_id);
        try q.bindInt(2, again.published.revision_id);
        try testing.expect(try q.step());
        try testing.expectEqual(@as(i64, @intCast(first.transcript_blocks)), q.columnInt(0));
        try testing.expectEqual(@as(i64, 1), q.columnInt(1));
        try testing.expectEqualStrings("other-vision", q.columnText(2));
    }
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, engines, gone, &diag));
}

test "new frames for a saved source: its transcript stays, and a dead vision model costs nothing (needs ffmpeg)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    const clip = try std.fs.path.join(a, &.{ rig.root, "bars.mp4" });
    try makeClip(a, rig.tools, clip, "smptebars=duration=6:size=320x240:rate=10", true);
    var fakes: Fakes = .{};
    var diag: Diag = .{};
    var opts: types.Options = .{ .db_path = rig.db_path, .input = clip, .env = &rig.env };
    const first = try addVideo(testing.io, testing.allocator, a, fakes.engines(), opts, &diag);
    const source = first.published.source_id;
    const units = fakes.units;

    opts.again = .{ .source_id = source, .frames = true };
    var engines = fakes.engines();
    engines.whisper_model = "not-used";
    const Dead = struct {
        fn describe(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, why: *[]const u8) EngineError![]const u8 {
            why.* = "no answer";
            return error.EngineFailed;
        }
    };
    engines.describeFn = Dead.describe;
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, engines, opts, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message, "was kept") != null);
    try testing.expectEqual(first.published.revision_id, try rig.currentRevision(source));

    // Even the same pictures: they were asked for again.
    engines.describeFn = fakes.engines().describeFn;
    const again = try addVideo(testing.io, testing.allocator, a, engines, opts, &diag);
    try testing.expectEqual(units, fakes.units);
    try testing.expect(again.published.new_revision);
    try testing.expectEqual(source, again.published.source_id);
    try testing.expectEqual(first.transcript_blocks, again.transcript_blocks);
    try testing.expectEqual(@as(usize, 1), again.frames_described);
    const old = try rig.frameMedia(a, first.published.revision_id);
    const new = try rig.frameMedia(a, again.published.revision_id);
    try testing.expect(!std.mem.eql(u8, old[0], new[0]));
    _ = try rig.frameBytes(a, new[0]);
    {
        const lib = try store.Store.open(rig.db_path, null);
        defer lib.close();
        const saved = (try lib.imageSource(a, source)).?;
        try testing.expect(std.mem.indexOf(u8, saved.meta, "fake-whisper") != null);
        var speakers: usize = 0;
        for (saved.capture.blocks) |block| speakers += @intFromBool(block.kind == .transcript and block.speaker.len > 0 and block.end_ms != null);
        try testing.expectEqual(first.transcript_blocks, speakers);
    }
    // Only the transcript: the frames stay, their pictures where they are;
    // then with new descriptions of them.
    const Later = struct {
        fn describe(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: *[]const u8) EngineError![]const u8 {
            return "Seven coloured stripes.";
        }
    };
    for ([_]bool{ false, true }) |descriptions| {
        engines.whisper_model = "new-whisper";
        engines.vision_model = "new-vision";
        engines.describeFn = if (descriptions) Later.describe else Dead.describe;
        opts.again = .{ .source_id = source, .transcript = true, .descriptions = descriptions };
        const before = fakes.units;
        const spoken = try addVideo(testing.io, testing.allocator, a, engines, opts, &diag);
        try testing.expectEqual(before + 1, fakes.units);
        try testing.expect(spoken.published.new_revision);
        const kept = try rig.frameMedia(a, spoken.published.revision_id);
        try testing.expectEqualStrings(new[0], kept[0]);
        _ = try rig.frameBytes(a, kept[0]);
        const lib = try store.Store.open(rig.db_path, null);
        defer lib.close();
        const saved = (try lib.imageSource(a, source)).?;
        try testing.expect(std.mem.indexOf(u8, saved.meta, "new-whisper") != null);
        try testing.expectEqual(descriptions, std.mem.indexOf(u8, saved.meta, "new-vision") != null);
        try testing.expectEqual(@as(usize, if (descriptions) 1 else 0), (try lib.search(a, try lib.everything(a), "stripes", 5)).len);
    }
    // No speech model: what it has is kept.
    engines.transcribeFn = null;
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, engines, opts, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message, "was kept") != null);
    opts.again = .{ .source_id = source, .frames = true };
    // Another file is not this source's video.
    const other = try std.fs.path.join(a, &.{ rig.root, "other-bars.mp4" });
    try makeClip(a, rig.tools, other, "testsrc=duration=6:size=320x240:rate=10", true);
    opts.input = other;
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, engines, opts, &diag));
}

test "two clips with the same transcript keep their own frames; the same clip again is the same revision" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    // Two pictures, one transcript (the fakes'), one frame time (1 s).
    const one = try std.fs.path.join(a, &.{ rig.root, "bars-one.mp4" });
    const two = try std.fs.path.join(a, &.{ rig.root, "bars-two.mp4" });
    try makeClip(a, rig.tools, one, "smptebars=duration=6:size=320x240:rate=10", true);
    try makeClip(a, rig.tools, two, "testsrc=duration=6:size=320x240:rate=10", true);
    var fakes: Fakes = .{};
    var diag: Diag = .{};
    const first = try addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = rig.db_path, .input = one, .env = &rig.env }, &diag);
    const second = try addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = rig.db_path, .input = two, .env = &rig.env }, &diag);
    try testing.expect(first.published.new_revision and second.published.new_revision);
    try testing.expect(first.published.source_id != second.published.source_id);

    const first_media = try rig.frameMedia(a, first.published.revision_id);
    const second_media = try rig.frameMedia(a, second.published.revision_id);
    try testing.expectEqual(@as(usize, 1), first_media.len);
    try testing.expectEqual(@as(usize, 1), second_media.len);
    // Each revision's frame has its own folder and its own picture.
    try testing.expect(!std.mem.eql(u8, first_media[0], second_media[0]));
    const first_bytes = try rig.frameBytes(a, first_media[0]);
    const second_bytes = try rig.frameBytes(a, second_media[0]);
    try testing.expect(first_bytes.len > 0 and second_bytes.len > 0);
    try testing.expect(!std.mem.eql(u8, first_bytes, second_bytes));
    const media_dir = try std.fs.path.join(a, &.{ rig.research, media_root });
    try testing.expectEqual(@as(usize, 2), try countEntries(a, media_dir));

    // The first clip again: the same pictures, so the same revision, and
    // nothing new in `media`.
    const again = try addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = rig.db_path, .input = one, .env = &rig.env }, &diag);
    try testing.expect(!again.published.new_revision);
    try testing.expectEqual(first.published.revision_id, again.published.revision_id);
    try testing.expectEqual(@as(usize, 2), try countEntries(a, media_dir));
    try testing.expectEqualSlices(u8, first_bytes, try rig.frameBytes(a, first_media[0]));
    try testing.expectEqual(@as(usize, 0), try countEntries(a, try std.fs.path.join(a, &.{ rig.research, "jobs" })));
}

test "a failed import leaves the frames of the revision before it as they were" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    const clip = try std.fs.path.join(a, &.{ rig.root, "bars.mp4" });
    try makeClip(a, rig.tools, clip, "smptebars=duration=6:size=320x240:rate=10", true);
    var fakes: Fakes = .{};
    var diag: Diag = .{};
    const first = try addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = rig.db_path, .input = clip, .env = &rig.env }, &diag);
    const media = (try rig.frameMedia(a, first.published.revision_id))[0];
    const before = try rig.frameBytes(a, media);
    const media_dir = try std.fs.path.join(a, &.{ rig.research, media_root });

    // The file changes (another picture, the same times), and saving it fails.
    try makeClip(a, rig.tools, clip, "testsrc=duration=6:size=320x240:rate=10", true);
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, fakes.engines(), .{
        .db_path = rig.db_path,
        .input = clip,
        .env = &rig.env,
        .fail_after_evidence = 1,
    }, &diag));
    try testing.expectEqual(Failure.failed, diag.failure);
    // Nothing of the failed import is left, and nothing it touched changed.
    try testing.expectEqualSlices(u8, before, try rig.frameBytes(a, media));
    try testing.expectEqual(@as(usize, 1), try countEntries(a, media_dir));
    try testing.expectEqual(@as(usize, 0), try countEntries(a, try std.fs.path.join(a, &.{ rig.research, "jobs" })));
    try testing.expectEqual(first.published.revision_id, try rig.currentRevision(first.published.source_id));

    // A cancel just before saving: the same.
    var cancel: std.atomic.Value(bool) = .init(false);
    const Late = struct {
        var flag: *std.atomic.Value(bool) = undefined;
        fn emit(_: ?*anyopaque, event: Event) void {
            if (event.stage == .describing) flag.store(true, .release);
        }
    };
    Late.flag = &cancel;
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, fakes.engines(), .{
        .db_path = rig.db_path,
        .input = clip,
        .env = &rig.env,
        .cancel = &cancel,
        .sink = .{ .emitFn = Late.emit },
    }, &diag));
    try testing.expectEqual(Failure.cancelled, diag.failure);
    try testing.expectEqualSlices(u8, before, try rig.frameBytes(a, media));
    try testing.expectEqual(@as(usize, 1), try countEntries(a, media_dir));

    // Saved this time: the changed picture is a new revision in its own
    // folder, and the old revision's frame is still the old picture.
    const changed = try addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = rig.db_path, .input = clip, .env = &rig.env }, &diag);
    try testing.expect(changed.published.new_revision);
    try testing.expectEqual(first.published.source_id, changed.published.source_id);
    const new_media = (try rig.frameMedia(a, changed.published.revision_id))[0];
    try testing.expect(!std.mem.eql(u8, media, new_media));
    try testing.expectEqualSlices(u8, before, try rig.frameBytes(a, media));
    try testing.expect(!std.mem.eql(u8, before, try rig.frameBytes(a, new_media)));
    try testing.expectEqual(@as(usize, 2), try countEntries(a, media_dir));
}

test "the disk cap stops the downloader, while it runs or just after, and what it wrote goes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    // A stand-in yt-dlp that writes 3 MB where --paths says (one file in a
    // subfolder, which the old count skipped), then hangs or exits at once.
    const scripts = [_][]const u8{
        \\#!/bin/sh
        \\while [ $# -gt 0 ]; do [ "$1" = "--paths" ] && dir="$2"; shift; done
        \\mkdir -p "$dir/dQw4w9WgXcQ.parts"
        \\head -c 1500000 /dev/zero > "$dir/dQw4w9WgXcQ.parts/a.part"
        \\head -c 1500000 /dev/zero > "$dir/dQw4w9WgXcQ.f399.mp4.part"
        \\sleep 60 &
        \\wait
        ,
        \\#!/bin/sh
        \\while [ $# -gt 0 ]; do [ "$1" = "--paths" ] && dir="$2"; shift; done
        \\head -c 3000000 /dev/zero > "$dir/dQw4w9WgXcQ.mp4"
        \\: > "$dir/dQw4w9WgXcQ.info.json"
        \\echo "GHOSTPEN_FILE $dir/dQw4w9WgXcQ.mp4"
        ,
    };
    for (scripts) |script| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try testDir(a, &tmp);
        const job = try std.fs.path.join(a, &.{ root, "job" });
        try std.Io.Dir.cwd().createDirPath(testing.io, job);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "yt-dlp", .data = script, .flags = .{ .permissions = .executable_file } });
        var diag: Diag = .{};
        const began = std.Io.Clock.awake.now(testing.io);
        const got = downloadWith(a, .{
            .ytdlp = try std.fs.path.join(a, &.{ root, "yt-dlp" }),
            .id = youtubeId("https://youtu.be/dQw4w9WgXcQ").?,
            .job_dir = job,
        }, .{ .db_path = "", .input = "", .env = &env, .max_job_bytes = 1024 * 1024 }, &diag);
        try testing.expectError(error.VideoFailed, got);
        try testing.expectEqual(Failure.blocked, diag.failure);
        try testing.expect(std.mem.indexOf(u8, diag.message, "size limit") != null);
        // Killed (its `sleep 60` too), not waited for.
        try testing.expect(began.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 20_000);
        for ([_][]const u8{ "dQw4w9WgXcQ.f399.mp4.part", "dQw4w9WgXcQ.mp4", "dQw4w9WgXcQ.info.json" }) |name|
            try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fs.path.join(a, &.{ job, name }), .{}));
    }
}

test "a download: yt-dlp runs in the job folder with its own home, and only the file it tagged inside it is taken" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", "/home/someone");
    try env.put("XDG_CONFIG_HOME", "/home/someone/.config");
    const Case = struct { says: []const u8, failure: ?Failure };
    const cases = [_]Case{
        .{ .says = "echo \"GHOSTPEN_FILE $dir/dQw4w9WgXcQ.mp4\"", .failure = null },
        // A path outside the job, a second file, another video's file, none at all.
        .{ .says = "echo \"GHOSTPEN_FILE /etc/passwd\"", .failure = .helper_outdated },
        .{ .says = "echo \"GHOSTPEN_FILE $dir/../dQw4w9WgXcQ.mp4\"", .failure = .helper_outdated },
        .{ .says = "echo \"GHOSTPEN_FILE $dir/dQw4w9WgXcQ.mp4\"; echo \"GHOSTPEN_FILE $dir/dQw4w9WgXcQ.mkv\"", .failure = .helper_outdated },
        .{ .says = "echo \"GHOSTPEN_FILE $dir/aaaaaaaaaaa.mp4\"", .failure = .helper_outdated },
        .{ .says = "true", .failure = .failed },
        .{ .says = "echo 'ERROR: [youtube] dQw4w9WgXcQ: Sign in to confirm you are not a bot' >&2", .failure = .blocked },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try testDir(a, &tmp);
        const job = try std.fs.path.join(a, &.{ root, "job" });
        try std.Io.Dir.cwd().createDirPath(testing.io, job);
        // Several files of the right extension: the first one found used to win.
        const script = try std.fmt.allocPrint(a,
            \\#!/bin/sh
            \\while [ $# -gt 0 ]; do [ "$1" = "--paths" ] && dir="$2"; shift; done
            \\echo video > "$dir/dQw4w9WgXcQ.mp4"
            \\echo other > "$dir/dQw4w9WgXcQ.mkv"
            \\echo other > "$dir/aaaaaaaaaaa.mp4"
            \\echo outside > "$dir/../dQw4w9WgXcQ.mp4"
            \\printf '{{"id":"dQw4w9WgXcQ","title":"A talk","duration":6}}' > "$dir/dQw4w9WgXcQ.info.json"
            \\printf '%s\n%s\n%s\n' "$(pwd)" "$HOME" "$XDG_CONFIG_HOME" > "$dir/where"
            \\{s}
        , .{case.says});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "yt-dlp", .data = script, .flags = .{ .permissions = .executable_file } });
        var diag: Diag = .{};
        const got = downloadWith(a, .{
            .ytdlp = try std.fs.path.join(a, &.{ root, "yt-dlp" }),
            .id = youtubeId("https://youtu.be/dQw4w9WgXcQ").?,
            .job_dir = job,
        }, .{ .db_path = "", .input = "", .env = &env }, &diag);
        const where = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(a, &.{ job, "where" }), a, .limited(64 * 1024));
        const home = try std.fs.path.join(a, &.{ job, "home" });
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n{s}\n{s}\n", .{ job, home, home }), where);
        if (case.failure) |failure| {
            try testing.expectError(error.VideoFailed, got);
            try testing.expectEqual(failure, diag.failure);
        } else {
            const downloaded = try got;
            try testing.expectEqualStrings(try std.fs.path.join(a, &.{ job, "dQw4w9WgXcQ.mp4" }), downloaded.media);
            try testing.expectEqualStrings("A talk", downloaded.info.title);
        }
    }
}

test "an absurd duration from ffprobe is refused before ffmpeg runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testDir(a, &tmp);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clip.mp4", .data = "not really a video" });
    const ran = try std.fs.path.join(a, &.{ root, "ffmpeg-ran" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ffmpeg", .data = try std.fmt.allocPrint(a, "#!/bin/sh\n: > '{s}'\n", .{ran}), .flags = .{ .permissions = .executable_file } });
    const Case = struct { format: []const u8, failure: Failure, says: []const u8 };
    const cases = [_]Case{
        .{ .format = "\"duration\":\"1e300\"", .failure = .blocked, .says = "longer than" },
        .{ .format = "\"duration\":\"inf\"", .failure = .bad_input, .says = "how long" },
        .{ .format = "\"duration\":\"-1\"", .failure = .bad_input, .says = "how long" },
        .{ .format = "\"duration\":\"5\",\"nb_streams\":100000", .failure = .bad_input, .says = "streams" },
        .{ .format = "\"duration\":\"5\",\"format_name\":\"hls\"", .failure = .bad_input, .says = "playlist" },
    };
    var fakes: Fakes = .{};
    for (cases) |case| {
        const probe_script = try std.fmt.allocPrint(a,
            \\#!/bin/sh
            \\cat <<'JSON'
            \\{{"streams":[{{"index":0,"codec_type":"video"}},{{"index":1,"codec_type":"audio"}}],"format":{{{s}}}}}
            \\JSON
        , .{case.format});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "ffprobe", .data = probe_script, .flags = .{ .permissions = .executable_file } });
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("GHOSTPEN_FFMPEG", try std.fs.path.join(a, &.{ root, "ffmpeg" }));
        try env.put("GHOSTPEN_FFPROBE", try std.fs.path.join(a, &.{ root, "ffprobe" }));
        var diag: Diag = .{};
        const got = addVideo(testing.io, testing.allocator, a, fakes.engines(), .{
            .db_path = try std.fs.path.joinZ(a, &.{ root, "Research", "research.db" }),
            .input = try std.fs.path.join(a, &.{ root, "clip.mp4" }),
            .env = &env,
        }, &diag);
        try testing.expectError(error.VideoFailed, got);
        try testing.expectEqual(case.failure, diag.failure);
        try testing.expect(std.mem.indexOf(u8, diag.message, case.says) != null);
    }
    // Nothing was decoded, transcribed or described, and no job is left.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, ran, .{}));
    try testing.expectEqual(@as(usize, 0), fakes.units + fakes.frames);
    try testing.expectEqual(@as(usize, 0), try countEntries(a, try std.fs.path.join(a, &.{ root, "Research", "jobs" })));
}

test "a playlist file is not media: ffmpeg's own demuxers refuse it (needs ffmpeg)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    try makeClip(a, rig.tools, try std.fs.path.join(a, &.{ rig.root, "bars.mp4" }), "smptebars=duration=6:size=320x240:rate=10", true);
    // A local playlist and a concat script that name the clip beside them.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "list.m3u8", .data = "#EXTM3U\n#EXTINF:6,\nbars.mp4\n#EXT-X-ENDLIST\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "list.ffconcat", .data = "ffconcat version 1.0\nfile 'bars.mp4'\n" });
    var fakes: Fakes = .{};
    for ([_][]const u8{ "list.m3u8", "list.ffconcat" }) |name| {
        var diag: Diag = .{};
        try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, fakes.engines(), .{
            .db_path = rig.db_path,
            .input = try std.fs.path.join(a, &.{ rig.root, name }),
            .env = &rig.env,
        }, &diag));
        try testing.expectEqual(Failure.bad_input, diag.failure);
    }
    try testing.expectEqual(@as(usize, 0), fakes.units + fakes.frames);
}

test "video only, audio only and no speech model: what there is gets indexed, and the rest is named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    const silent = try std.fs.path.join(a, &.{ rig.root, "bars-silent.mp4" });
    const song = try std.fs.path.join(a, &.{ rig.root, "tone.m4a" });
    const both = try std.fs.path.join(a, &.{ rig.root, "bars.mp4" });
    try makeClip(a, rig.tools, silent, "smptebars=duration=6:size=320x240:rate=10", false);
    try makeClip(a, rig.tools, song, null, true);
    try makeClip(a, rig.tools, both, "smptebars=duration=6:size=320x240:rate=10", true);
    var fakes: Fakes = .{};
    var diag: Diag = .{};

    // No audio track: the frames alone, with no speech model asked for.
    var frames_only = fakes.engines();
    frames_only.transcribeFn = null;
    const seen = try addVideo(testing.io, testing.allocator, a, frames_only, .{ .db_path = rig.db_path, .input = silent, .env = &rig.env }, &diag);
    try testing.expectEqual(@as(usize, 0), seen.transcript_blocks);
    try testing.expectEqual(@as(usize, 1), seen.frames_described);
    try testing.expectEqual(@as(usize, 1), seen.skipped.len);
    try testing.expect(std.mem.indexOf(u8, seen.skipped[0], "no audio track") != null);

    // Audio, but no speech model: still the frames, and why there is no transcript.
    frames_only.no_speech_reason = "the speech model isn't downloaded";
    const partial = try addVideo(testing.io, testing.allocator, a, frames_only, .{ .db_path = rig.db_path, .input = both, .env = &rig.env }, &diag);
    try testing.expectEqual(@as(usize, 0), partial.transcript_blocks);
    try testing.expectEqual(@as(usize, 1), partial.frames_described);
    try testing.expect(std.mem.indexOf(u8, partial.skipped[0], "transcript: the speech model isn't downloaded") != null);
    try testing.expectEqual(@as(usize, 0), fakes.units);

    // Audio only: the transcript, no frames, nothing in `media`.
    const heard = try addVideo(testing.io, testing.allocator, a, fakes.engines(), .{ .db_path = rig.db_path, .input = song, .env = &rig.env }, &diag);
    try testing.expectEqual(@as(usize, 2), heard.transcript_blocks);
    try testing.expectEqual(@as(usize, 0), heard.frames_described);
    try testing.expect(std.mem.indexOf(u8, heard.skipped[0], "no video track") != null);
    try testing.expectEqual(@as(usize, 0), (try rig.frameMedia(a, heard.published.revision_id)).len);

    // Audio only and no speech model: nothing to index, and the message says why.
    try testing.expectError(error.VideoFailed, addVideo(testing.io, testing.allocator, a, frames_only, .{ .db_path = rig.db_path, .input = song, .env = &rig.env }, &diag));
    try testing.expectEqual(Failure.failed, diag.failure);
    try testing.expect(std.mem.indexOf(u8, diag.message, "speech model isn't downloaded") != null);
}

const EdgeFakes = struct {
    units: usize = 0,
    cancel: ?*std.atomic.Value(bool) = null,

    /// Speech to the very end of each unit and from the start of the next,
    /// with times past the unit that a model can hallucinate.
    fn transcribe(ctx: ?*anyopaque, arena: std.mem.Allocator, samples: []const f32, _: types.Cancel, _: *[]const u8) EngineError![]Seg {
        const self: *EdgeFakes = @ptrCast(@alignCast(ctx.?));
        self.units += 1;
        const unit_ms = @as(u64, samples.len) * 1000 / sample_rate;
        if (self.units == 1) return arena.dupe(Seg, &.{.{ .start_ms = unit_ms - 4_000, .end_ms = unit_ms + 90_000, .text = "The sentence starts in one unit" }});
        return arena.dupe(Seg, &.{.{ .start_ms = 0, .end_ms = 2_000, .text = "and ends in the next." }});
    }

    /// The model fails just as the user cancels.
    fn fails(ctx: ?*anyopaque, _: std.mem.Allocator, _: []const f32, _: types.Cancel, why: *[]const u8) EngineError![]Seg {
        const self: *EdgeFakes = @ptrCast(@alignCast(ctx.?));
        self.cancel.?.store(true, .release);
        why.* = "The speech model fell over.";
        return error.EngineFailed;
    }
};

test "a turn across the five-minute unit boundary is one turn; times stay inside their unit; a cancel isn't masked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rig = (try Rig.init(a, &tmp)) orelse return error.SkipZigTest;
    const wav_path = try std.fs.path.join(a, &.{ rig.root, "audio.wav" });
    const made = try runTool(testing.io, a, &.{
        rig.tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-f",        "lavfi", "-i",     "sine=frequency=440:duration=310",
        "-ac",            "1",        "-ar",          "16000",     "-c:a",  "pcm_s16le", "-y",    wav_path,
    }, null, .{ .timeout_ms = 60_000 }, null);
    try testing.expect(made.ok);
    var edge: EdgeFakes = .{};
    const engines: Engines = .{ .ctx = &edge, .transcribeFn = EdgeFakes.transcribe };
    var diag: Diag = .{};
    const segs = try transcribeAll(testRun(a, engines, .{ .db_path = "", .input = "", .env = &rig.env }, &diag), wav_path, EdgeFakes.transcribe);
    try testing.expectEqual(@as(usize, 2), edge.units);
    try testing.expectEqual(@as(usize, 2), segs.len);
    // The first unit ends where the second starts: its last segment is cut
    // at the unit's end, not 90 s past it.
    try testing.expect(segs[0].end_ms <= 300_000 and segs[0].end_ms >= 285_000);
    try testing.expectEqual(segs[0].end_ms, segs[1].start_ms);
    try testing.expectEqual(segs[1].start_ms + 2_000, segs[1].end_ms);
    const turns = try mergeTurns(a, segs, max_turn_ms);
    try testing.expectEqual(@as(usize, 1), turns.len);
    try testing.expectEqualStrings("The sentence starts in one unit and ends in the next.", turns[0].text);
    try testing.expectEqual(segs[0].start_ms, turns[0].start_ms);
    try testing.expectEqual(segs[1].end_ms, turns[0].end_ms);

    var cancel: std.atomic.Value(bool) = .init(false);
    edge = .{ .cancel = &cancel };
    try testing.expectError(error.VideoFailed, transcribeAll(testRun(a, engines, .{ .db_path = "", .input = "", .env = &rig.env, .cancel = &cancel }, &diag), wav_path, EdgeFakes.fails));
    try testing.expectEqual(Failure.cancelled, diag.failure);
}

test "abandoned job folders are swept; a running import's folder is not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const research = try testDir(a, &tmp);
    var diag: Diag = .{};
    // A folder whose owner is gone: its lock file is there, held by nobody.
    try tmp.dir.createDirPath(testing.io, "jobs/0000000000000000");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jobs/0000000000000000/lock", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "jobs/0000000000000000/dQw4w9WgXcQ.mp4.part", .data = "half a video" });
    // One being made right now: no lock file yet.
    try tmp.dir.createDirPath(testing.io, "jobs/1111111111111111");

    var no_env = std.process.Environ.Map.init(a);
    const job = try pipeline.createJob(testRun(a, .{ .transcribeFn = null }, .{ .db_path = "", .input = "", .env = &no_env }, &diag), research);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "jobs/0000000000000000", .{}));
    try tmp.dir.access(testing.io, "jobs/1111111111111111", .{});
    // Another import (or another GhostPen) sweeping leaves the running job alone.
    sweepJobs(testing.io, a, research);
    try std.Io.Dir.cwd().access(testing.io, job.dir, .{});
    job.end(testing.io);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, job.dir, .{}));
}
