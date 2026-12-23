//! Desktop Research video import: one job at a time on a worker thread,
//! its progress events and its commands (the pipeline is src/research_video.zig).
const std = @import("std");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const video = @import("research_video.zig");
const whisper_models = @import("models.zig");
const speakers = @import("speakers.zig");
const app = @import("research_app.zig");
const indexing = @import("research_ui_index.zig");
const settings = @import("research_ui_settings.zig");
const images = @import("research_images.zig");
const vision = @import("research_vision.zig");
const topics = @import("research_ui_topics.zig");

/// A video import's progress: the pipeline's stages, then `saved` (the
/// revision is published; embedding follows on `research-progress`) or `failed`.
pub const VideoProgress = struct {
    job_id: []const u8,
    stage: enum { acquiring, probing, transcribing, diarizing, describing, publishing, saved, failed },
    /// Within acquiring and transcribing.
    percent: ?u8 = null,
    /// Frame `index` of `total` while describing.
    index: usize = 0,
    total: usize = 0,
    /// What kind of failure, so the window offers the right next step.
    failure: ?video.Failure = null,
    message: ?[]const u8 = null,
    published: ?app.Published = null,
    frames_described: usize = 0,
    /// What the import left out, and why.
    skipped: []const []const u8 = &.{},
    /// What is being imported (the link, or the file the user picked), so
    /// the row can name it and offer Retry whatever it missed before.
    input: ?[]const u8 = null,
};

const VideoStarted = struct { input: []const u8, youtube: bool };

/// The import that is running, for a window that was closed and opened
/// again: enough to put its row back in Activity.
const VideoActive = struct {
    job_id: []const u8,
    input: []const u8,
    collection: []const u8,
    describe_frames: bool,
    /// A saved source run again; null = an import.
    again: ?video.Again,
    progress: VideoProgress,
};

const VideoHelpers = struct {
    helpers: video.HelperStatus,
    /// The speech model video import transcribes with (Settings → Captions).
    whisper_model: []const u8,
    whisper_downloaded: bool,
};

/// The video imports of this process. One runs at a time (it holds the
/// speech and the vision model); `jobs` owns it and its worker thread from
/// the start to the app's end, so a cancel reaches exactly that job and
/// nothing of it outlives the app unannounced.
const VideoJobs = struct {
    mutex: std.Io.Mutex = .init,
    /// The import that is running; null between imports.
    current: ?*VideoJob = null,
    /// The last worker started: joined before the next one starts, or when
    /// the app ends.
    thread: ?std.Thread = null,
    /// The app is ending: no new imports, and no more events.
    closing: std.atomic.Value(bool) = .init(false),

    /// How long the app's end waits for a cancelled import to clean up
    /// (kill its tool, delete its job folder). Past it the process ends
    /// anyway and the folder is swept at the next start.
    const shutdown_wait_ms = 5_000;

    /// Cancel the import with this id; false when it isn't the one running.
    fn cancel(self: *VideoJobs, job_id: []const u8) bool {
        self.mutex.lockUncancelable(app.io());
        defer self.mutex.unlock(app.io());
        const job = self.current orelse return false;
        if (!std.mem.eql(u8, job.job_id, job_id)) return false;
        job.cancel.store(true, .release);
        return true;
    }

    /// The worker's last act: the job stops being the running one, then is freed.
    fn finish(self: *VideoJobs, job: *VideoJob) void {
        self.mutex.lockUncancelable(app.io());
        if (self.current == job) self.current = null;
        self.mutex.unlock(app.io());
        job.free(std.heap.smp_allocator);
    }

    fn busy(self: *VideoJobs) bool {
        self.mutex.lockUncancelable(app.io());
        defer self.mutex.unlock(app.io());
        return self.current != null;
    }

    /// The app is ending: stop the events, cancel the running import and
    /// wait (a bounded time) for its worker to clean up and return.
    fn shutdown(self: *VideoJobs) void {
        self.closing.store(true, .release);
        self.mutex.lockUncancelable(app.io());
        if (self.current) |job| job.cancel.store(true, .release);
        const thread = self.thread;
        self.thread = null;
        self.mutex.unlock(app.io());
        const worker = thread orelse return;
        var waited: u32 = 0;
        while (self.busy() and waited < shutdown_wait_ms) : (waited += 50) app.io().sleep(.fromMilliseconds(50), .awake) catch {};
        // Still inside a model call that can't be interrupted: the process
        // ends without it.
        if (self.busy()) worker.detach() else worker.join();
    }
};

var video_jobs: VideoJobs = .{};

/// The typed emitter for a video import's stages (any thread).
const events = oriel.App.events(struct { @"ghostpen://research-video": VideoProgress });

/// Sweep the job folders an earlier GhostPen left behind (when the app starts).
pub fn videoStartup() void {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const path = app.databasePath(arena) catch return;
    video.sweepJobs(app.io(), arena, std.fs.path.dirname(path) orelse return);
}

/// Cancel the running video import and wait for it (when the app ends).
pub fn videoShutdown() void {
    video_jobs.shutdown();
}

const VideoJob = struct {
    input: []const u8,
    collection: []const u8,
    job_id: []const u8,
    describe_frames: bool,
    again: ?video.Again = null,
    /// This job's own cancel: set by its id, or by the app's end.
    cancel: std.atomic.Value(bool) = .init(false),
    /// The last stage sent, for a window that reattaches (under `video_jobs.mutex`).
    last: video.Event = .{ .stage = .acquiring },

    fn create(gpa: std.mem.Allocator, input: []const u8, collection: []const u8, job_id: []const u8, describe_frames: bool) !*VideoJob {
        const job = try gpa.create(VideoJob);
        errdefer gpa.destroy(job);
        job.* = .{ .input = try gpa.dupe(u8, input), .collection = undefined, .job_id = undefined, .describe_frames = describe_frames };
        errdefer gpa.free(job.input);
        job.collection = try gpa.dupe(u8, collection);
        errdefer gpa.free(job.collection);
        job.job_id = try gpa.dupe(u8, job_id);
        return job;
    }

    fn free(job: *VideoJob, gpa: std.mem.Allocator) void {
        gpa.free(job.input);
        gpa.free(job.collection);
        gpa.free(job.job_id);
        gpa.destroy(job);
    }
};

/// A video event for the window, unless the app is ending.
fn emitVideo(update: VideoProgress) void {
    if (video_jobs.closing.load(.acquire)) return;
    events.emit(.@"ghostpen://research-video", update);
}

fn stageProgress(job_id: []const u8, input: []const u8, event: video.Event) VideoProgress {
    return .{
        .job_id = job_id,
        .input = input,
        .stage = switch (event.stage) {
            .acquiring => .acquiring,
            .probing => .probing,
            .transcribing => .transcribing,
            .diarizing => .diarizing,
            .describing => .describing,
            .publishing => .publishing,
        },
        .percent = event.percent,
        .index = event.index,
        .total = event.total,
    };
}

/// GhostPen's models for one video import: the captions' whisper model
/// (when it is downloaded: without it the import is frames only, and says
/// so), the meetings' speaker model and, when frames are wanted, the
/// selected vision profile. The desktop app and the CLI both build them here.
pub fn videoEngines(arena: std.mem.Allocator, describe_frames: bool) !video.Real {
    const gpa = std.heap.smp_allocator;
    const s = app.settings(arena) catch app.Settings{};
    const whisper = try arena.dupe(u8, s.captions.model);
    const found = whisper_models.resolve(app.io(), gpa, whisper) catch null;
    if (found) |path| gpa.free(path);
    var real: video.Real = .{
        .io = app.io(),
        .gpa = gpa,
        .whisper_model = whisper,
        .whisper_ready = found != null,
        .speaker_model = try arena.dupe(u8, s.meetings.speakerModel),
        .diarizer = if (speakers.available) .{ .default_model = speakers.default_model, .findFn = findSpeakers } else null,
    };
    if (!describe_frames) return real;
    const db = try app.openLibrary(arena);
    defer db.close();
    real.vision_profile = try settings.resolvedVisionProfile(arena, db, s);
    return real;
}

fn findSpeakers(arena: std.mem.Allocator, meeting: *@import("meeting_store.zig").Meeting, wav_path: []const u8, model: []const u8) anyerror!void {
    const Quiet = struct {
        fn report(_: void, _: f64) void {}
    };
    return speakers.findSpeakers(arena, meeting, .{ .path = wav_path, .model_id = model }, {}, Quiet.report);
}

fn videoStage(ctx: ?*anyopaque, event: video.Event) void {
    const job: *VideoJob = @ptrCast(@alignCast(ctx.?));
    video_jobs.mutex.lockUncancelable(app.io());
    job.last = event;
    video_jobs.mutex.unlock(app.io());
    emitVideo(stageProgress(job.job_id, job.input, event));
}

fn videoFailed(job: *const VideoJob, failure: video.Failure, message: []const u8) void {
    emitVideo(.{ .job_id = job.job_id, .stage = .failed, .failure = failure, .message = message, .input = job.input });
}

fn runVideo(arena: std.mem.Allocator, job: *VideoJob) !void {
    var real = try videoEngines(arena, job.describe_frames);
    real.vision_cancel = &job.cancel;
    const path = try app.databasePath(arena);
    var diag: video.Diag = .{};
    const added = video.addVideo(app.io(), std.heap.smp_allocator, arena, real.engines(), .{
        .db_path = path,
        .input = job.input,
        .collection = job.collection,
        .env = app.env(),
        .describe_frames = job.describe_frames,
        .again = job.again,
        .cancel = &job.cancel,
        .sink = .{ .ctx = job, .emitFn = videoStage },
    }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.VideoFailed => return videoFailed(job, diag.failure, diag.message),
    };
    // The app is ending: the revision is saved, and the next start indexes it.
    if (video_jobs.closing.load(.acquire)) return;
    const db = try app.openLibrary(arena);
    defer db.close();
    const first = try db.db.prepare("SELECT id FROM evidence WHERE revision_id = ?1 ORDER BY ordinal LIMIT 1");
    defer first.finalize();
    try first.bindInt(1, added.published.revision_id);
    emitVideo(.{
        .job_id = job.job_id,
        .stage = .saved,
        .published = .{
            .source_id = added.published.source_id,
            .revision_id = added.published.revision_id,
            .collection_id = added.published.collection_id,
            .new_revision = added.published.new_revision,
            .evidence_count = added.published.evidence_count,
            .title = added.title,
            .first_evidence_id = if (try first.step()) first.columnInt(0) else 0,
        },
        .frames_described = added.frames_described,
        .skipped = added.skipped,
        .input = job.input,
    });
    topics.afterImport(arena, db, added.published.source_id);
    indexing.startIndex(added.published.collection_id, job.job_id) catch
        app.events.emit(.@"ghostpen://research-progress", .{ .job_id = job.job_id, .stage = .keyword_only, .reason = "Could not start indexing. Try Index now." });
}

fn videoWorker(job: *VideoJob) void {
    const gpa = std.heap.smp_allocator;
    defer video_jobs.finish(job);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    runVideo(scratch.allocator(), job) catch |err|
        videoFailed(job, .failed, if (err == error.CommandFailed) oriel.ipc.errorText(err) else @errorName(err));
}

/// Check a video import's input and start its worker; the stages follow as events.
fn startVideo(arena: std.mem.Allocator, raw: []const u8, name: []const u8, job_id: []const u8, describe_frames: bool, confirmed: bool) !VideoStarted {
    const collection = try app.checkCollection(name);
    const input = std.mem.trim(u8, raw, " \t\r\n");
    if (job_id.len == 0 or job_id.len > 64) return oriel.ipc.fail("A video import needs a job id of 1 to 64 bytes.", .{});
    const youtube = video.youtubeId(input) != null;
    if (video.isLink(input) and !youtube)
        return oriel.ipc.fail("Enter a YouTube video link (not a playlist or a channel), or choose a local file.", .{});
    if (youtube and !confirmed)
        return oriel.ipc.fail("Confirm that you are allowed to download this video first.", .{});
    if (!youtube) std.Io.Dir.cwd().access(app.io(), input, .{}) catch
        return oriel.ipc.fail("There is no file at {s}.", .{input});
    // Everything that can fail is done before the worker exists: once it
    // is started the job is the worker's, and this call only returns.
    const reply: VideoStarted = .{ .input = try arena.dupe(u8, input), .youtube = youtube };
    try launch(try VideoJob.create(std.heap.smp_allocator, input, collection, job_id, describe_frames));
    return reply;
}

/// Give a job its worker; it is freed here when it can't have one.
fn launch(job: *VideoJob) !void {
    const gpa = std.heap.smp_allocator;
    var owned = false;
    defer if (!owned) job.free(gpa);

    video_jobs.mutex.lockUncancelable(app.io());
    defer video_jobs.mutex.unlock(app.io());
    if (video_jobs.closing.load(.acquire)) return oriel.ipc.fail("GhostPen is closing.", .{});
    if (video_jobs.current != null) return oriel.ipc.fail("Another video import is running: wait for it, or cancel it in Activity.", .{});
    // The import before this one is over: its worker has returned, or is
    // about to (it gave up `current` as its last act).
    if (video_jobs.thread) |finished| {
        video_jobs.mutex.unlock(app.io());
        finished.join();
        video_jobs.mutex.lockUncancelable(app.io());
        video_jobs.thread = null;
        if (video_jobs.current != null) return oriel.ipc.fail("Another video import is running: wait for it, or cancel it in Activity.", .{});
    }
    video_jobs.current = job;
    video_jobs.thread = std.Thread.spawn(.{}, videoWorker, .{job}) catch {
        video_jobs.current = null;
        return oriel.ipc.fail("Could not start the video import.", .{});
    };
    owned = true;
}

pub const Commands = struct {
    /// Import a YouTube video (`confirmed`: the user said they may download
    /// it) or a local video/audio file (`input` null: ask with the file
    /// picker) on a worker thread. Returns at once; null when the picker
    /// was cancelled. app.Progress and the result arrive as
    /// `ghostpen://research-video` events for `job_id`.
    pub fn research_add_video(arena: std.mem.Allocator, args: struct {
        input: ?[]const u8 = null,
        collection: []const u8 = store.default_collection,
        job_id: []const u8,
        describe_frames: bool = true,
        confirmed: bool = false,
    }) !?VideoStarted {
        const input = args.input orelse (oriel.dialog.openFile(arena, .{ .title = "Choose a video or audio file" }) catch |err|
            return oriel.ipc.fail("Could not open the file picker ({s}).", .{@errorName(err)})) orelse return null;
        return try startVideo(arena, input, args.collection, args.job_id, args.describe_frames, args.confirmed);
    }

    /// Make parts of a saved video again: its transcript, its frames (always
    /// with their descriptions) or only the descriptions of those it has. A
    /// job like an import: the same events, the same Cancel.
    pub fn research_run_again(arena: std.mem.Allocator, args: struct {
        source_id: i64,
        job_id: []const u8,
        transcript: bool = false,
        frames: bool = false,
        descriptions: bool = false,
    }) !VideoStarted {
        if (args.job_id.len == 0 or args.job_id.len > 64) return oriel.ipc.fail("A video import needs a job id of 1 to 64 bytes.", .{});
        if (!args.transcript and !args.frames and !args.descriptions) return oriel.ipc.fail("Choose what to make again.", .{});
        const db = try app.openLibrary(arena);
        defer db.close();
        const saved = (try db.imageSource(arena, args.source_id)) orelse return oriel.ipc.fail("This source is no longer in the library.", .{});
        const url = saved.capture.canonical_url;
        const input = if (std.mem.startsWith(u8, url, "file://")) url["file://".len..] else url;
        const youtube = video.youtubeId(input) != null;
        // It may be the job's to free as soon as it is launched.
        const job = try VideoJob.create(std.heap.smp_allocator, input, saved.collection, args.job_id, true);
        job.again = .{ .source_id = args.source_id, .transcript = args.transcript, .frames = args.frames, .descriptions = args.descriptions };
        if (!args.transcript and !args.frames) job.last = .{ .stage = .describing };
        try launch(job);
        return .{ .input = input, .youtube = youtube };
    }

    /// Stop the video import `job_id` (its download and partial files go).
    /// False when that import isn't running: it ended, or it is another
    /// row's (one row's Cancel never stops another's import).
    pub fn research_cancel_video(_: std.mem.Allocator, args: struct { job_id: []const u8 }) !bool {
        return video_jobs.cancel(args.job_id);
    }

    /// The video import that is running, with the last stage it reported;
    /// null when none is. A window opened again puts its row back from this.
    pub fn research_video_active(arena: std.mem.Allocator) !?VideoActive {
        video_jobs.mutex.lockUncancelable(app.io());
        defer video_jobs.mutex.unlock(app.io());
        const job = video_jobs.current orelse return null;
        const job_id = try arena.dupe(u8, job.job_id);
        return .{
            .job_id = job_id,
            .input = try arena.dupe(u8, job.input),
            .collection = try arena.dupe(u8, job.collection),
            .describe_frames = job.describe_frames,
            .again = job.again,
            .progress = stageProgress(job_id, try arena.dupe(u8, job.input), job.last),
        };
    }

    /// A frame's picture (`media/<folder>/<ms>.jpg`, relative to the
    /// research folder) as a `data:` URL for the window, which can't load
    /// `file:` addresses; null when `media` isn't such a name or the file
    /// is gone or isn't a picture.
    pub fn research_frame_file(arena: std.mem.Allocator, args: struct { media: []const u8 }) !?[]const u8 {
        const db_path = try app.databasePath(arena);
        const path = (try video.mediaPath(arena, std.fs.path.dirname(db_path) orelse return null, args.media)) orelse return null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(app.io(), path, arena, .limited(vision.max_image_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return try images.dataUrl(arena, vision.sniff(bytes) orelse return null, bytes);
    }

    /// What video import needs and whether it is here: yt-dlp (version,
    /// missing or outdated), ffmpeg, a JavaScript runtime, the speech model.
    pub fn research_video_helpers(arena: std.mem.Allocator) !VideoHelpers {
        const override = blk: {
            const db = try app.openLibrary(arena);
            defer db.close();
            break :blk video.ytdlpPathSetting(db, arena) catch "";
        };
        const s = app.settings(arena) catch app.Settings{};
        const gpa = std.heap.smp_allocator;
        const found = whisper_models.resolve(app.io(), gpa, s.captions.model) catch null;
        if (found) |p| gpa.free(p);
        return .{
            .helpers = try video.helperStatus(app.io(), arena, app.env(), override),
            .whisper_model = try arena.dupe(u8, s.captions.model),
            .whisper_downloaded = found != null,
        };
    }
};

test "video import refuses what isn't a confirmed YouTube video or an existing file, before any work" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const cases = [_]struct { input: []const u8, confirmed: bool, says: []const u8 }{
        .{ .input = "https://www.youtube.com/playlist?list=PL1234567890", .confirmed = true, .says = "not a playlist" },
        .{ .input = "https://example.com/talk.mp4", .confirmed = true, .says = "YouTube video link" },
        .{ .input = "https://youtu.be/dQw4w9WgXcQ", .confirmed = false, .says = "allowed to download" },
        .{ .input = "/nonexistent/ghostpen/talk.mp4", .confirmed = true, .says = "no file at" },
    };
    for (cases) |case| {
        const request = try std.json.Stringify.valueAlloc(arena, .{
            .cmd = "research_add_video",
            .args = .{ .input = case.input, .job_id = "1", .confirmed = case.confirmed },
        }, .{});
        try std.testing.expectError(error.CommandFailed, oriel.ipc.dispatch(Commands, arena, request, std.testing.io));
        try std.testing.expect(std.mem.indexOf(u8, oriel.ipc.errorText(error.CommandFailed), case.says) != null);
        try std.testing.expect(!video_jobs.busy());
    }
    // No import is running: a cancel for any id reaches nothing.
    try std.testing.expect(!try Commands.research_cancel_video(arena, .{ .job_id = "1" }));
}

test "a video cancel reaches the job with that id, and no other" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const gpa = std.heap.smp_allocator;
    // The running import, as `startVideo` leaves it (without its worker).
    const job = try VideoJob.create(gpa, "/videos/talk.mp4", "Talks", "job-7", true);
    video_jobs.mutex.lockUncancelable(app.io());
    video_jobs.current = job;
    video_jobs.mutex.unlock(app.io());

    // Another Activity row (a queued import, an open file picker, an old
    // failed row) cancels: the running import carries on.
    for ([_][]const u8{ "job-8", "job-", "job-70", "", "7" }) |other| {
        try std.testing.expect(!try Commands.research_cancel_video(arena, .{ .job_id = other }));
        try std.testing.expect(!job.cancel.load(.acquire));
    }
    // A second import can't start, and can't take the first one's flag.
    const request = try std.json.Stringify.valueAlloc(arena, .{ .cmd = "research_add_video", .args = .{ .input = "/", .job_id = "job-8" } }, .{});
    try std.testing.expectError(error.CommandFailed, oriel.ipc.dispatch(Commands, arena, request, std.testing.io));
    try std.testing.expect(std.mem.indexOf(u8, oriel.ipc.errorText(error.CommandFailed), "Another video import") != null);
    try std.testing.expect(!job.cancel.load(.acquire));

    // A reopened window finds it, with the last stage it reported.
    video_jobs.mutex.lockUncancelable(app.io());
    job.last = .{ .stage = .describing, .index = 3, .total = 12 };
    video_jobs.mutex.unlock(app.io());
    const active = (try Commands.research_video_active(arena)).?;
    try std.testing.expectEqualStrings("job-7", active.job_id);
    try std.testing.expectEqualStrings("Talks", active.collection);
    try std.testing.expectEqual(@as(usize, 3), active.progress.index);

    // Its own row cancels it.
    try std.testing.expect(try Commands.research_cancel_video(arena, .{ .job_id = "job-7" }));
    try std.testing.expect(job.cancel.load(.acquire));

    // The worker's end: no job is running, and a late cancel finds none.
    video_jobs.finish(job);
    try std.testing.expect(!video_jobs.busy());
    try std.testing.expect(!try Commands.research_cancel_video(arena, .{ .job_id = "job-7" }));
    try std.testing.expectEqual(@as(?VideoActive, null), try Commands.research_video_active(arena));
}

test "the app's end cancels the running import, waits for its worker and sends no more events" {
    defer video_jobs = .{};
    const gpa = std.heap.smp_allocator;
    const job = try VideoJob.create(gpa, "/videos/talk.mp4", "Talks", "job-9", true);
    // A worker that does what the pipeline does: runs until its cancel is set.
    const Worker = struct {
        fn run(running: *VideoJob) void {
            while (!running.cancel.load(.acquire)) std.testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
            // What a cancelled import reports as it ends: dropped, the app is closing.
            videoFailed(running, .cancelled, "The import was cancelled.");
            video_jobs.finish(running);
        }
    };
    video_jobs.current = job;
    video_jobs.thread = try std.Thread.spawn(.{}, Worker.run, .{job});
    videoShutdown();
    try std.testing.expect(video_jobs.closing.load(.acquire));
    try std.testing.expect(!video_jobs.busy());
    try std.testing.expectEqual(@as(?std.Thread, null), video_jobs.thread);
}
