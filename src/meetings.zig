//! Meetings (MEETINGS.md): captions in meeting mode record system audio
//! (the others) and the microphone (me) to a meeting folder; when they
//! stop, the save pipeline merges the tracks, transcribes the whole
//! recording, labels the speakers, proofreads the transcript with the
//! active profile and writes the Markdown. The Meetings window lists,
//! plays and edits them (commands below).
//!
//! Threads: each track is written by its capture thread (captions.zig);
//! the pipeline runs on one worker thread, a meeting at a time.

const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const services = @import("app_services.zig");
const models = @import("models.zig");
const ai = @import("ai.zig");
const wav = @import("wav.zig");
const store = @import("meeting_store.zig");
const voices = @import("voices.zig");
const speakers = @import("speakers.zig");

const meeting_ai = @import("meeting_ai.zig");
const meeting_media = @import("meeting_media.zig");
const meeting_transcription = @import("meeting_transcription.zig");

const App = oriel.App;
const events = @import("app_events.zig").events;
const log = std.log.scoped(.meetings);
const gpa = std.heap.smp_allocator;
const rate = models.sample_rate;

pub const Meeting = store.Meeting;

// ---- where meetings live --------------------------------------------------------------------

/// The meetings folder: the setting, else Documents/GhostPen/Meetings.
pub fn rootDir(arena: std.mem.Allocator) ![]const u8 {
    const s = try services.context.?.shared.get(services.io(), arena);
    const dir = std.mem.trim(u8, s.meetings.dir, " \t");
    if (dir.len > 0) return expandHome(arena, dir);
    // Android: no home or Documents folder an app can write; the app's own data.
    if (builtin.abi.isAndroid()) return std.fs.path.join(arena, &.{ try oriel.paths.appData(arena, .{ .name = "GhostPen" }), "Meetings" });
    return std.fs.path.join(arena, &.{ try documentsDir(arena), "GhostPen", "Meetings" });
}

fn home(arena: std.mem.Allocator) ![]const u8 {
    const env = services.context.?.environ_map.*;
    const h = (if (builtin.os.tag == .windows) env.get("USERPROFILE") else env.get("HOME")) orelse return error.NoHomeDir;
    return arena.dupe(u8, h);
}

fn expandHome(arena: std.mem.Allocator, p: []const u8) ![]const u8 {
    if (p.len >= 1 and p[0] == '~' and (p.len == 1 or p[1] == '/' or p[1] == '\\'))
        return std.fmt.allocPrint(arena, "{s}{s}", .{ try home(arena), p[1..] });
    return arena.dupe(u8, p);
}

/// The user's Documents folder: on Linux the (localized) XDG one from
/// user-dirs.dirs, e.g. ~/Documentos; else ~/Documents.
fn documentsDir(arena: std.mem.Allocator) ![]const u8 {
    const h = try home(arena);
    if (builtin.os.tag == .linux) xdg: {
        const config = if (services.context.?.environ_map.*.get("XDG_CONFIG_HOME")) |c| try arena.dupe(u8, c) else try std.fs.path.join(arena, &.{ h, ".config" });
        const file = try std.fs.path.join(arena, &.{ config, "user-dirs.dirs" });
        const body = std.Io.Dir.cwd().readFileAlloc(services.io(), file, arena, .limited(64 * 1024)) catch break :xdg;
        if (xdgDocuments(arena, body, h) catch null) |d| return d;
    }
    return std.fs.path.join(arena, &.{ h, "Documents" });
}

/// `XDG_DOCUMENTS_DIR="$HOME/Documentos"` → "/home/me/Documentos".
fn xdgDocuments(arena: std.mem.Allocator, body: []const u8, h: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const key = "XDG_DOCUMENTS_DIR=";
        if (!std.mem.startsWith(u8, line, key)) continue;
        const v = std.mem.trim(u8, line[key.len..], "\"");
        if (std.mem.startsWith(u8, v, "$HOME")) {
            const rest = v["$HOME".len..];
            // "$HOME/" alone means "no Documents folder": the default then.
            if (std.mem.trim(u8, rest, "/").len == 0) return null;
            return try std.fmt.allocPrint(arena, "{s}{s}", .{ h, rest });
        }
        if (std.fs.path.isAbsolute(v)) return try arena.dupe(u8, v);
    }
    return null;
}

test xdgDocuments {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/home/u/Documentos", (try xdgDocuments(a, "# c\nXDG_DESKTOP_DIR=\"$HOME/Escritorio\"\nXDG_DOCUMENTS_DIR=\"$HOME/Documentos\"\n", "/home/u")).?);
    try std.testing.expect((try xdgDocuments(a, "XDG_DOCUMENTS_DIR=\"$HOME/\"\n", "/home/u")) == null);
    try std.testing.expectEqualStrings("/data/docs", (try xdgDocuments(a, "XDG_DOCUMENTS_DIR=\"/data/docs\"", "/home/u")).?);
}

// ---- the recording -------------------------------------------------------------------------

/// One track's writer, owned by its capture thread.
const Track = struct {
    writer: ?wav.Writer = null,
    failed: bool = false,

    /// Write `samples`, first padding with silence when the track fell
    /// behind the clock by over a second (it opened late, or the sound
    /// server stopped sending: a suspended output), so both tracks stay
    /// in step with each other and with the captions' times.
    fn write(t: *Track, rec: *Recording, samples: []const f32) void {
        const w = &(t.writer orelse return);
        if (t.failed) return;
        const expected = rec.elapsedFrames();
        const after = w.frames + samples.len;
        const result = blk: {
            if (expected > after + rate) w.writeSilence(expected - after) catch |err| break :blk err;
            w.write(samples) catch |err| break :blk err;
        };
        _ = result catch |err| {
            t.failed = true;
            log.err("meeting {s}: writing the recording failed ({s})", .{ rec.id, @errorName(err) });
            events.emit(.@"ghostpen://caption-error", "Recording the meeting failed (is the disk full?). Captions go on.");
        };
    }
};

pub const Recording = struct {
    id: []u8,
    root: []u8,
    start: std.Io.Clock.Timestamp,
    started_ms: i64,
    others: Track = .{},
    me: Track = .{},

    fn elapsedFrames(r: *const Recording) u64 {
        const ms = r.start.durationTo(std.Io.Clock.Timestamp.now(services.io(), .awake)).raw.toMilliseconds();
        return @intCast(@divTrunc(@max(ms, 0) * rate, 1000));
    }

    pub fn elapsedSeconds(r: *const Recording) f64 {
        return @as(f64, @floatFromInt(r.elapsedFrames())) / rate;
    }

    pub fn writeOthers(r: *Recording, samples: []const f32) void {
        r.others.write(r, samples);
    }

    pub fn writeMe(r: *Recording, samples: []const f32) void {
        r.me.write(r, samples);
    }

    /// Stop recording (the capture threads have stopped): close the tracks
    /// and hand the meeting to the save pipeline, or delete it when nothing
    /// was recorded. Frees `r`.
    pub fn end(r: *Recording) void {
        active_mutex.lockUncancelable(services.io());
        const was = active == r;
        if (was) active = null;
        active_mutex.unlock(services.io());
        if (was) services.context.?.refreshTrayIcon();
        defer {
            gpa.free(r.id);
            gpa.free(r.root);
            gpa.destroy(r);
        }
        var frames: u64 = 0;
        inline for (.{ &r.others, &r.me }) |t| if (t.writer) |*w| {
            frames = @max(frames, w.frames);
            w.finish() catch |err| log.warn("meeting {s}: closing a track ({s})", .{ r.id, @errorName(err) });
            t.writer = null;
        };
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Under a second: a start that failed, or Stop right away.
        if (frames < rate) {
            store.remove(services.io(), arena, r.root, r.id) catch |err| log.warn("meeting {s}: removing the empty meeting ({s})", .{ r.id, @errorName(err) });
            return;
        }
        var m = store.load(services.io(), arena, r.root, r.id) catch Meeting{};
        m.durationMs = frames * 1000 / rate;
        m.state = "saving";
        store.save(services.io(), arena, r.root, r.id, m) catch |err| log.warn("meeting {s}: {s}", .{ r.id, @errorName(err) });
        emitState(r.id, m.state, 0, "");
        enqueue(r.root, r.id, .all) catch |err| {
            log.err("meeting {s}: can't queue save ({s})", .{ r.id, @errorName(err) });
            m.message = "The meeting worker couldn't start. Choose Transcribe again to retry saving.";
            setState(arena, r.root, r.id, &m, "error", 0);
        };
    }
};

var active_mutex: std.Io.Mutex = .init;
var active: ?*Recording = null;

/// Stop pressed: the meeting stops counting as recording now, not when its
/// threads have finished (a transcription in flight takes seconds), so
/// the overlay's REC clock stops and its "Saving…" shows right away.
pub fn markStopped(r: *Recording) void {
    active_mutex.lockUncancelable(services.io());
    const was = active == r;
    if (was) active = null;
    active_mutex.unlock(services.io());
    if (was) {
        emitState(r.id, "saving", 0, "");
        services.context.?.refreshTrayIcon();
    }
}

/// Start a meeting: its folder, meeting.json and the tracks' files. The
/// caller (captions.zig) feeds the tracks and calls `end`.
pub fn begin(mic: bool) !*Recording {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try services.context.?.shared.get(services.io(), arena);
    const root = try rootDir(arena);
    const now = store.localNow();
    const id = try store.createFolder(services.io(), arena, root, now);
    errdefer store.remove(services.io(), arena, root, id) catch {};

    var shown: [32]u8 = undefined;
    const started_ms = std.Io.Clock.real.now(services.io()).toMilliseconds();
    var title_buf: [64]u8 = undefined;
    const m: Meeting = .{
        .title = try std.fmt.bufPrint(&title_buf, "Meeting {s}", .{try store.displayTime(&shown, now)}),
        .startedAt = started_ms,
        .startedLocal = try store.displayTime(&shown, now),
        .mic = mic,
        .language = s.captions.language,
        .model = s.captions.model,
        .state = "recording",
    };
    try store.save(services.io(), arena, root, id, m);

    const r = try gpa.create(Recording);
    errdefer gpa.destroy(r);
    const owned_id = try gpa.dupe(u8, id);
    errdefer gpa.free(owned_id);
    const owned_root = try gpa.dupe(u8, root);
    errdefer gpa.free(owned_root);
    r.* = .{
        .id = owned_id,
        .root = owned_root,
        .start = std.Io.Clock.Timestamp.now(services.io(), .awake),
        .started_ms = started_ms,
    };
    r.others.writer = try wav.Writer.create(services.io(), try store.path(arena, root, id, store.others_track), rate);
    if (mic) r.me.writer = wav.Writer.create(services.io(), try store.path(arena, root, id, store.me_track), rate) catch |err| blk: {
        log.warn("meeting {s}: no microphone track ({s})", .{ id, @errorName(err) });
        break :blk null;
    };
    active_mutex.lockUncancelable(services.io());
    active = r;
    active_mutex.unlock(services.io());
    services.context.?.refreshTrayIcon();
    log.info("meeting {s}: recording{s}", .{ id, if (mic) " (with the microphone)" else "" });
    return r;
}

/// The microphone could not be opened: the meeting goes on without it.
pub fn dropMic(r: *Recording) void {
    if (r.me.writer) |*w| {
        w.finish() catch {};
        r.me.writer = null;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (store.path(arena.allocator(), r.root, r.id, store.me_track)) |p| std.Io.Dir.cwd().deleteFile(services.io(), p) catch {} else |_| {}
    }
}

pub const RecordingStatus = struct { id: []const u8, seconds: f64 };

pub fn recordingStatus(arena: std.mem.Allocator) !?RecordingStatus {
    active_mutex.lockUncancelable(services.io());
    defer active_mutex.unlock(services.io());
    const r = active orelse return null;
    return .{ .id = try arena.dupe(u8, r.id), .seconds = r.elapsedSeconds() };
}

/// A meeting is recording now (Stop not pressed yet).
pub fn isRecording() bool {
    active_mutex.lockUncancelable(services.io());
    defer active_mutex.unlock(services.io());
    return active != null;
}

fn isActive(id: []const u8) bool {
    active_mutex.lockUncancelable(services.io());
    defer active_mutex.unlock(services.io());
    return if (active) |r| std.mem.eql(u8, r.id, id) else false;
}

// ---- the save pipeline -----------------------------------------------------------------------

pub const Step = enum { all, transcribe, speakers, proofread, summary, ask };

/// `prompt` and `note` (the answer to replace, "" = a new one) for `.ask`.
const Job = struct {
    root: []u8,
    id: []u8,
    step: Step,
    prompt: []u8 = &.{},
    note: []u8 = &.{},
    queuedAt: std.Io.Timestamp,

    fn init(root: []const u8, id: []const u8, step: Step, prompt: []const u8, note: []const u8) !Job {
        const owned_root = try gpa.dupe(u8, root);
        errdefer gpa.free(owned_root);
        const owned_id = try gpa.dupe(u8, id);
        errdefer gpa.free(owned_id);
        const owned_prompt = try gpa.dupe(u8, prompt);
        errdefer gpa.free(owned_prompt);
        const owned_note = try gpa.dupe(u8, note);
        return .{ .root = owned_root, .id = owned_id, .step = step, .prompt = owned_prompt, .note = owned_note, .queuedAt = std.Io.Clock.awake.now(services.io()) };
    }

    fn deinit(j: Job) void {
        gpa.free(j.root);
        gpa.free(j.id);
        gpa.free(j.prompt);
        gpa.free(j.note);
    }
};

var queue_mutex: std.Io.Mutex = .init;
var queue: std.ArrayList(Job) = .empty;
var worker_running = false;
/// The meeting the worker is on (guarded by `queue_mutex`).
var working_on: ?[]u8 = null;
var transcribing = false;
var transcription_cancel: std.atomic.Value(bool) = .init(false);

fn enqueue(root: []const u8, id: []const u8, step: Step) !void {
    try enqueueJob(root, id, step, "", "");
}

fn enqueueJob(root: []const u8, id: []const u8, step: Step, prompt: []const u8, note: []const u8) !void {
    queue_mutex.lockUncancelable(services.io());
    defer queue_mutex.unlock(services.io());
    // The same step for the same meeting queued twice is once; questions all go.
    if (step != .ask) for (queue.items) |j| if (std.mem.eql(u8, j.id, id) and std.mem.eql(u8, j.root, root) and j.step == step) return;
    const job = try Job.init(root, id, step, prompt, note);
    errdefer job.deinit();
    try queue.append(gpa, job);
    if (worker_running) return;
    const t = std.Thread.spawn(.{}, workerMain, .{}) catch |err| {
        _ = queue.pop().?;
        log.err("meetings: no worker thread ({s})", .{@errorName(err)});
        return err;
    };
    t.detach();
    worker_running = true;
}

fn busyWith(id: []const u8) bool {
    queue_mutex.lockUncancelable(services.io());
    defer queue_mutex.unlock(services.io());
    if (working_on) |w| if (std.mem.eql(u8, w, id)) return true;
    for (queue.items) |j| if (std.mem.eql(u8, j.id, id)) return true;
    return false;
}

fn workerMain() void {
    while (true) {
        queue_mutex.lockUncancelable(services.io());
        if (queue.items.len == 0) {
            worker_running = false;
            queue_mutex.unlock(services.io());
            return;
        }
        const job = queue.orderedRemove(0);
        working_on = job.id;
        queue_mutex.unlock(services.io());

        run(job);

        queue_mutex.lockUncancelable(services.io());
        working_on = null;
        queue_mutex.unlock(services.io());
        job.deinit();
    }
}

const emitState = meeting_ai.emitState;

fn setState(arena: std.mem.Allocator, root: []const u8, id: []const u8, m: *Meeting, state: []const u8, progress: f64) void {
    m.state = state;
    store.save(services.io(), arena, root, id, m.*) catch |err| log.warn("meeting {s}: {s}", .{ id, @errorName(err) });
    emitState(id, state, progress, m.message);
}

fn run(job: Job) void {
    const root = job.root;
    const id = job.id;
    const step = job.step;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var m = store.load(services.io(), arena, root, id) catch |err| return log.warn("meeting {s}: {s}", .{ id, @errorName(err) });
    m.message = "";
    const began = std.Io.Clock.awake.now(services.io());
    runSteps(arena, root, id, &m, job) catch |err| {
        if (err == error.Cancelled) {
            m.message = "Transcription stopped.";
            setState(arena, root, id, &m, "ready", 1);
            return;
        }
        const msg = if (err == error.CommandFailed) oriel.ipc.errorText(err) else @errorName(err);
        log.warn("meeting {s}: {s}", .{ id, msg });
        m.message = arena.dupe(u8, msg) catch "";
        setState(arena, root, id, &m, "error", 0);
        if (step == .all) notifyDone(id, "Meeting not fully saved", m.message);
        return;
    };
    setState(arena, root, id, &m, "ready", 1);
    // Tests (tests/e2e-meetings.sh): a question asked once the meeting is saved.
    if (step == .all) if (services.context.?.environ_map.*.get("GHOSTPEN_TEST_ASK")) |q| {
        enqueueJob(root, id, .ask, q, "") catch |err| log.warn("meeting {s}: can't queue question ({s})", .{ id, @errorName(err) });
    };
    if (step == .all) {
        var dur: [16]u8 = undefined;
        const body = std.fmt.allocPrint(arena, "{s} · {s}{s}{s}", .{
            if (m.title.len > 0) m.title else "Meeting",
            store.clock(&dur, @as(f64, @floatFromInt(m.durationMs)) / 1000.0),
            if (m.message.len > 0) "\n" else "",
            m.message,
        }) catch "";
        notifyDone(id, "Meeting saved", body);
    }
    log.info("meeting {s}: {s} done in {d} s", .{ id, @tagName(step), began.durationTo(std.Io.Clock.awake.now(services.io())).toSeconds() });
}

fn runSteps(arena: std.mem.Allocator, root: []const u8, id: []const u8, m: *Meeting, job: Job) !void {
    const step = job.step;
    const s = try services.context.?.shared.get(services.io(), arena);
    if (step == .ask) {
        var chat: meeting_ai.ChatRun = .{ .arena = arena, .id = id, .prompt = job.prompt, .began = job.queuedAt };
        defer meeting_ai.clearChatStatus();
        chat.totals.queueMs = chat.elapsed();
        chat.publish(.loading_conversation, null);
        setState(arena, root, id, m, "asking", 0);
        const answer = try meeting_ai.askMeeting(arena, root, id, .{ .m = m.*, .s = s, .prompt = job.prompt }, &chat);
        var stats = chat.snapshot();
        stats.elapsedMs = chat.elapsed();
        m.notes = try meeting_ai.withNote(arena, m.notes, job.note, job.prompt, answer, stats);
        chat.publish(.complete, null);
        return;
    }
    if (step == .summary) {
        if (m.segments.len == 0) return oriel.ipc.fail("Nothing to summarize: the meeting has no transcript.", .{});
        setState(arena, root, id, m, "summarizing", 0);
        m.summary = try meeting_ai.summarize(arena, id, m.*, s);
        return;
    }
    if (step == .all or step == .transcribe) try runTranscription(arena, root, id, m, s);
    if (step == .all or step == .transcribe or step == .speakers) {
        try diarize(arena, root, id, m, s);
    }
    const proofread = switch (step) {
        .all => s.meetings.proofread,
        .proofread => true,
        else => false,
    };
    if (proofread and m.segments.len > 0) {
        setState(arena, root, id, m, "proofreading", 0);
        proofreadMeeting(arena, root, id, m, s) catch |err| {
            // The transcript stands: say why there is no clean text.
            const why = if (err == error.CommandFailed) oriel.ipc.errorText(err) else @errorName(err);
            m.message = try std.fmt.allocPrint(arena, "The proofread failed ({s}): run it again from the meeting's menu.", .{why});
        };
    }
    if (step == .all and s.meetings.summary and m.segments.len > 0) {
        setState(arena, root, id, m, "summarizing", 0);
        if (meeting_ai.summarize(arena, id, m.*, s)) |sum| m.summary = sum else |err| {
            const why = if (err == error.CommandFailed) oriel.ipc.errorText(err) else @errorName(err);
            m.message = try std.fmt.allocPrint(arena, "The summary failed ({s}): summarize it again from the meeting's Summary tab.", .{why});
        }
    }
}

fn runTranscription(arena: std.mem.Allocator, root: []const u8, id: []const u8, m: *Meeting, s: services.Settings) !void {
    queue_mutex.lockUncancelable(services.io());
    transcription_cancel.store(false, .release);
    transcribing = true;
    queue_mutex.unlock(services.io());
    defer {
        queue_mutex.lockUncancelable(services.io());
        transcribing = false;
        queue_mutex.unlock(services.io());
    }
    setState(arena, root, id, m, "saving", 0);
    try mergeTracks(arena, root, id, m);
    if (transcription_cancel.load(.acquire)) return error.Cancelled;
    setState(arena, root, id, m, "transcribing", 0);
    try meeting_transcription.transcribe(arena, root, id, m, s.captions.model, &transcription_cancel);
}

fn diarize(arena: std.mem.Allocator, root: []const u8, id: []const u8, m: *Meeting, s: services.Settings) !void {
    setState(arena, root, id, m, "diarizing", 0);
    try labelSpeakers(arena, m);
    if (s.meetings.speakers and speakers.available and m.segments.len > 0) byVoice: {
        const model = if (s.meetings.speakerModel.len > 0) s.meetings.speakerModel else speakers.default_model;
        const Progress = struct {
            fn report(meeting_id: []const u8, p: f64) void {
                emitState(meeting_id, "diarizing", p, "");
            }
        };
        const audio = try store.path(arena, root, id, store.audio_name);
        speakers.findSpeakers(arena, m, .{ .path = audio, .model_id = model, .expected = s.meetings.expectedSpeakers }, id, Progress.report) catch |err| {
            log.warn("meeting {s}: speakers by voice: {s}", .{ id, @errorName(err) });
            m.message = try std.fmt.allocPrint(arena, "The speakers weren't told apart by voice ({s}): run \"Find the speakers again\" later.", .{@errorName(err)});
            break :byVoice;
        };
    }
}

/// others.wav (+ me.wav) → audio.wav (stereo with the mic: others left,
/// me right). Tracks of a crashed recording are repaired first.
fn mergeTracks(arena: std.mem.Allocator, root: []const u8, id: []const u8, m: *Meeting) !void {
    const cwd = std.Io.Dir.cwd();
    const others = try store.path(arena, root, id, store.others_track);
    const me = try store.path(arena, root, id, store.me_track);
    const out = try store.path(arena, root, id, store.audio_name);
    const has_others = if (cwd.access(services.io(), others, .{})) true else |_| false;
    if (!has_others) {
        // Merged already (a re-run after a crash later on): nothing to do.
        cwd.access(services.io(), out, .{}) catch return oriel.ipc.fail("The meeting's audio is missing.", .{});
        return;
    }
    try wav.repair(services.io(), others);
    const has_me = if (cwd.access(services.io(), me, .{})) true else |_| false;
    if (has_me) {
        try wav.repair(services.io(), me);
        const tmp = try store.path(arena, root, id, ".audio.wav.tmp");
        try wav.mergeStereo(services.io(), others, me, tmp);
        try cwd.rename(tmp, cwd, out, services.io());
        cwd.deleteFile(services.io(), others) catch {};
        cwd.deleteFile(services.io(), me) catch {};
    } else {
        try cwd.rename(others, cwd, out, services.io());
        m.mic = false;
    }
    const f = try cwd.openFile(services.io(), out, .{});
    defer f.close(services.io());
    const i = try wav.info(services.io(), f);
    m.durationMs = i.frames() * 1000 / i.rate;
}

/// A segment's words in recording time, on its speech. With VAD,
/// whisper.cpp transcribes the speech with the silences cut out, then
/// stretches the times back over the whole segment, silences included: a
/// sentence said in 3 s followed by 6 s of silence came back spread over
/// 9 s. The words are put back on the segment's loud stretches (`window`
/// is the transcribed window's audio). Times outside the segment are
/// replaced by each word's share of the text.
/// The speakers: "me" (the mic) and the others. Until speaker recognition
/// (MEETINGS.md phase 3) the others are one speaker; names given earlier
/// are kept.
fn labelSpeakers(arena: std.mem.Allocator, m: *Meeting) !void {
    var list: std.ArrayList(store.Speaker) = .empty;
    var used_me = false;
    var used_s1 = false;
    for (m.segments) |seg| {
        used_me = used_me or std.mem.eql(u8, seg.speaker, store.me_id);
        used_s1 = used_s1 or std.mem.eql(u8, seg.speaker, "s1");
    }
    if (used_me or m.mic) try list.append(arena, .{ .id = store.me_id, .name = m.keptName(store.me_id) orelse "Me" });
    if (used_s1 or !m.mic) try list.append(arena, .{ .id = "s1", .name = m.keptName("s1") orelse if (m.mic) "Others" else "Speaker 1" });
    m.speakers = list.items;
}

fn proofreadMeeting(arena: std.mem.Allocator, root: []const u8, id: []const u8, m: *Meeting, s: services.Settings) !void {
    const ts = try store.turns(arena, m.segments, 1200);
    const budget = meeting_ai.batchBudget(s);
    var final: std.ArrayList(store.Segment) = .empty;
    var i: usize = 0;
    var kept_raw: usize = 0;
    while (i < ts.len) {
        const b = try store.batch(arena, m.*, ts, i, budget);
        var diag: ai.Diag = .{};
        const answer = ai.complete(services.io(), gpa, arena, .{
            .profile = s.activeProfile(),
            .system = store.proofread_system,
            .user = .{ .text = b.text },
        }, &diag) catch |err| return if (err == error.AiFailed) oriel.ipc.fail("{s}", .{diag.message}) else err;
        const lines = try store.parseBatch(arena, answer, b.count);
        for (lines, 0..) |line, k| {
            const t = ts[i + k];
            const text = if (line) |l| store.stripSpeaker(l, m.speakerName(t.speaker)) else blk: {
                kept_raw += 1;
                break :blk t.text;
            };
            try final.append(arena, .{ .start = t.start, .end = t.end, .speaker = t.speaker, .text = text });
        }
        i += b.count;
        emitState(id, "proofreading", @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(ts.len)), "");
    }
    m.final = final.items;
    if (kept_raw > 0) {
        log.info("meeting {s}: {d} of {d} turns kept as transcribed (the answer skipped them)", .{ id, kept_raw, ts.len });
        m.message = try std.fmt.allocPrint(arena, "{d} of {d} passages kept as transcribed: the model skipped them.", .{ kept_raw, ts.len });
    }
    if (!m.titleEdited) title: {
        var start: std.ArrayList(u8) = .empty;
        for (m.final) |f| {
            if (start.items.len > 3000) break;
            try start.print(arena, "{s}: {s}\n", .{ m.speakerName(f.speaker), f.text });
        }
        var diag: ai.Diag = .{};
        const answer = ai.complete(services.io(), gpa, arena, .{
            .profile = s.activeProfile(),
            .system = store.title_system,
            .user = .{ .text = start.items },
        }, &diag) catch break :title;
        const t = try store.cleanTitle(arena, answer);
        if (t.len > 0) m.title = t;
    }
    _ = root;
}

/// After a crash: meetings left recording or half-processed are finished.
pub fn init() void {
    const t = std.Thread.spawn(.{}, resume_, .{}) catch return;
    t.detach();
}

fn resume_() void {
    services.io().sleep(.fromSeconds(3), .awake) catch return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = rootDir(arena) catch return;
    const all = store.list(services.io(), arena, root) catch return;
    for (all) |sum| {
        if (std.mem.eql(u8, sum.state, "ready") or std.mem.eql(u8, sum.state, "error")) continue;
        if (isActive(sum.id)) continue;
        log.info("meeting {s}: unfinished ({s}), finishing it", .{ sum.id, sum.state });
        enqueue(root, sum.id, .all) catch |err| {
            log.err("meeting {s}: can't queue recovery ({s})", .{ sum.id, @errorName(err) });
            var m = store.load(services.io(), arena, root, sum.id) catch continue;
            m.message = "The meeting worker couldn't start. Choose Transcribe again to retry saving.";
            setState(arena, root, sum.id, &m, "error", 0);
        };
    }
}

/// A desktop notification when a meeting is saved (the overlay may be
/// hidden by then), from the main thread.
fn notifyDone(id: []const u8, title: []const u8, body: []const u8) void {
    const Ctx = struct { title: [64]u8, title_len: usize, body: [256]u8, body_len: usize };
    var ctx: Ctx = .{ .title = undefined, .title_len = @min(title.len, 64), .body = undefined, .body_len = 0 };
    @memcpy(ctx.title[0..ctx.title_len], title[0..ctx.title_len]);
    // Cut on a UTF-8 boundary.
    var n = @min(body.len, ctx.body.len);
    while (n < body.len and n > 0 and (body[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(ctx.body[0..n], body[0..n]);
    ctx.body_len = n;
    const Show = struct {
        fn run(c: Ctx) void {
            oriel.notification.notify(.{ .id = "ghostpen-meeting", .title = c.title[0..c.title_len], .body = c.body[0..c.body_len] }) catch |err|
                log.warn("notification: {s}", .{@errorName(err)});
        }
    };
    App.runOnMain(ctx, Show.run);
    log.info("meeting {s}: {s}", .{ id, title });
}

// ---- commands ---------------------------------------------------------------------------

fn failId() error{CommandFailed} {
    return oriel.ipc.fail("No such meeting.", .{});
}

fn loadOrFail(arena: std.mem.Allocator, root: []const u8, id: []const u8) !Meeting {
    if (!store.validId(id)) return failId();
    return store.load(services.io(), arena, root, id) catch |err| switch (err) {
        error.FileNotFound => failId(),
        else => oriel.ipc.fail("Could not read the meeting ({s}).", .{@errorName(err)}),
    };
}

pub const Detail = struct {
    id: []const u8,
    meeting: Meeting,
    /// The audio's URL ("" while recording).
    audio: []const u8,
    folder: []const u8,
    busy: bool,
    personalNotes: []const u8,
};

var notes_mutex: std.Io.Mutex = .init;

pub const Commands = struct {
    pub const meetings_chat_status = meeting_ai.meetings_chat_status;

    pub fn open_meetings(_: std.mem.Allocator) void {
        services.context.?.showWindow("meetings", false);
    }

    pub fn meetings_list(arena: std.mem.Allocator, args: struct { query: []const u8 = "" }) ![]const store.Summary {
        const root = try rootDir(arena);
        const all = store.list(services.io(), arena, root) catch |err| return oriel.ipc.fail("Could not read {s} ({s}).", .{ root, @errorName(err) });
        const q = std.mem.trim(u8, args.query, " ");
        if (q.len == 0) return all;
        var out: std.ArrayList(store.Summary) = .empty;
        for (all) |sum| {
            const m = store.load(services.io(), arena, root, sum.id) catch continue;
            if (store.matches(m, q)) try out.append(arena, sum);
        }
        return out.items;
    }

    pub fn meetings_get(arena: std.mem.Allocator, args: struct { id: []const u8 }) !Detail {
        const root = try rootDir(arena);
        const m = try loadOrFail(arena, root, args.id);
        const recording = std.mem.eql(u8, m.state, "recording");
        const audio = if (recording) "" else blk: {
            const base = meeting_media.baseUrl(arena, root) catch |err| {
                log.warn("meetings: no media server ({s})", .{@errorName(err)});
                break :blk "";
            };
            const file = if (std.Io.Dir.cwd().access(services.io(), try store.path(arena, root, args.id, store.audio_name), .{})) store.audio_name else |_| store.others_track;
            break :blk try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ base, args.id, file });
        };
        return .{
            .id = args.id,
            .meeting = m,
            .audio = audio,
            .folder = try std.fs.path.join(arena, &.{ root, args.id }),
            .busy = busyWith(args.id) or isActive(args.id),
            .personalNotes = try store.loadPersonalNotes(services.io(), arena, root, args.id),
        };
    }

    pub fn meetings_save_notes(arena: std.mem.Allocator, args: struct { id: []const u8, text: []const u8 }) !void {
        const root = try rootDir(arena);
        notes_mutex.lockUncancelable(services.io());
        defer notes_mutex.unlock(services.io());
        _ = try loadOrFail(arena, root, args.id);
        store.savePersonalNotes(services.io(), arena, root, args.id, args.text) catch |err|
            return oriel.ipc.fail("Could not save your notes ({s}).", .{@errorName(err)});
    }

    /// The page's edits: title, speakers (names, merges), lines (text,
    /// speaker), clean text, and the answers kept (Delete on an answer).
    /// Only fields sent are changed.
    pub fn meetings_update(arena: std.mem.Allocator, args: struct {
        id: []const u8,
        title: ?[]const u8 = null,
        speakers: ?[]const store.Speaker = null,
        segments: ?[]const store.Segment = null,
        final: ?[]const store.Segment = null,
        notes: ?[]const store.Note = null,
    }) !Meeting {
        const root = try rootDir(arena);
        var m = try loadOrFail(arena, root, args.id);
        if (!m.editable() or busyWith(args.id)) return oriel.ipc.fail("Wait until the meeting is saved.", .{});
        if (args.title) |t| {
            const title = std.mem.trim(u8, t, " \t\r\n");
            if (title.len > 0) {
                m.title = title;
                m.titleEdited = true;
            }
        }
        if (args.speakers) |v| m.speakers = v;
        if (args.segments) |v| m.segments = v;
        if (args.final) |v| m.final = v;
        if (args.notes) |v| m.notes = try meeting_ai.keptNotes(arena, m.notes, v);
        store.check(m) catch return oriel.ipc.fail("That edit doesn't fit the meeting (unknown speaker or bad times).", .{});
        store.save(services.io(), arena, root, args.id, m) catch |err| return oriel.ipc.fail("Could not save the meeting ({s}).", .{@errorName(err)});
        return m;
    }

    pub fn meetings_delete(arena: std.mem.Allocator, args: struct { id: []const u8 }) !void {
        const root = try rootDir(arena);
        if (!store.validId(args.id)) return failId();
        if (isActive(args.id)) return oriel.ipc.fail("This meeting is still recording: stop the captions first.", .{});
        if (busyWith(args.id)) return oriel.ipc.fail("Wait until the meeting is saved.", .{});
        store.remove(services.io(), arena, root, args.id) catch |err| return oriel.ipc.fail("Could not delete the meeting ({s}).", .{@errorName(err)});
        log.info("meeting {s}: deleted", .{args.id});
    }

    /// Ask about the meeting: the answer is saved with it (a new note, or
    /// `note`'s answer replaced). Progress as `ghostpen://meeting` "asking".
    pub fn meetings_ask(arena: std.mem.Allocator, args: struct { id: []const u8, prompt: []const u8, note: []const u8 = "" }) !void {
        const root = try rootDir(arena);
        const m = try loadOrFail(arena, root, args.id);
        if (std.mem.eql(u8, m.state, "recording")) return oriel.ipc.fail("Wait until the meeting is saved.", .{});
        const personal_notes = try store.loadPersonalNotes(services.io(), arena, root, args.id);
        if (m.segments.len == 0 and m.final.len == 0 and m.summary.len == 0 and m.notes.len == 0 and personal_notes.len == 0)
            return oriel.ipc.fail("Nothing to ask about yet. Add notes or transcribe the meeting first.", .{});
        const prompt = std.mem.trim(u8, args.prompt, " \t\r\n");
        if (prompt.len == 0) return oriel.ipc.fail("Write what you want to know.", .{});
        if (prompt.len > 4000) return oriel.ipc.fail("That request is too long.", .{});
        enqueueJob(root, args.id, .ask, prompt, args.note) catch |err| return oriel.ipc.fail("Could not queue the question ({s}). Try again.", .{@errorName(err)});
    }

    /// Run a step: "transcribe" (and everything after), "speakers",
    /// "proofread", or "summary".
    pub fn meetings_reprocess(arena: std.mem.Allocator, args: struct { id: []const u8, step: []const u8 }) !void {
        const root = try rootDir(arena);
        const m = try loadOrFail(arena, root, args.id);
        if (!m.editable() or busyWith(args.id)) return oriel.ipc.fail("Wait until the meeting is saved.", .{});
        const step = std.meta.stringToEnum(Step, args.step) orelse return oriel.ipc.fail("Unknown step.", .{});
        if (step == .ask) return oriel.ipc.fail("Ask with meetings_ask (it needs the question).", .{});
        enqueue(root, args.id, step) catch |err| return oriel.ipc.fail("Could not queue the meeting ({s}). Try again.", .{@errorName(err)});
    }

    pub fn meetings_stop_transcription(_: std.mem.Allocator, args: struct { id: []const u8 }) bool {
        queue_mutex.lockUncancelable(services.io());
        defer queue_mutex.unlock(services.io());
        const active_id = working_on orelse return false;
        if (!transcribing or !std.mem.eql(u8, active_id, args.id)) return false;
        transcription_cancel.store(true, .release);
        return true;
    }

    /// The meeting as text: "transcript" or "final" (Markdown), "srt",
    /// "text" (the clean text, else the transcript, without times).
    pub fn meetings_export(arena: std.mem.Allocator, args: struct { id: []const u8, format: []const u8 }) ![]const u8 {
        const root = try rootDir(arena);
        const m = try loadOrFail(arena, root, args.id);
        const eql = std.mem.eql;
        const f = args.format;
        if (eql(u8, f, "transcript")) return store.renderTranscript(arena, m, m.segments);
        if (eql(u8, f, "final")) return store.renderTranscript(arena, m, if (m.final.len > 0) m.final else m.segments);
        if (eql(u8, f, "srt")) return store.renderSrt(arena, m, m.segments);
        if (eql(u8, f, "summary")) {
            if (m.summary.len == 0) return oriel.ipc.fail("No summary yet: summarize the meeting first.", .{});
            return std.fmt.allocPrint(arena, "# {s}\n\n{s}\n", .{ if (m.title.len > 0) m.title else "Meeting", m.summary });
        }
        if (eql(u8, f, "text")) {
            var out: std.ArrayList(u8) = .empty;
            for (try store.turns(arena, if (m.final.len > 0) m.final else m.segments, std.math.maxInt(usize))) |t|
                try out.print(arena, "{s}: {s}\n\n", .{ m.speakerName(t.speaker), t.text });
            return out.items;
        }
        return oriel.ipc.fail("Unknown format.", .{});
    }

    pub fn meetings_open_folder(arena: std.mem.Allocator, args: struct { id: []const u8 = "" }) !void {
        const root = try rootDir(arena);
        const folder = if (args.id.len == 0) root else blk: {
            if (!store.validId(args.id)) return failId();
            break :blk try std.fs.path.join(arena, &.{ root, args.id });
        };
        std.Io.Dir.cwd().createDirPath(services.io(), folder) catch {};
        const uri = try fileUri(arena, folder);
        App.openExternal(uri.ptr);
    }

    /// The window closed: stop serving the recordings.
    pub fn meetings_release_audio(_: std.mem.Allocator) void {
        meeting_media.stop();
    }

    pub fn meetings_folder(arena: std.mem.Allocator) ![]const u8 {
        return rootDir(arena);
    }

    // ---- known voices ----

    pub const VoiceInfo = struct { name: []const u8, meetings: u32, family: []const u8 };

    pub fn meetings_voices(arena: std.mem.Allocator) ![]const VoiceInfo {
        const f = voices.load(services.io(), arena, try voices.dataPath(arena)) catch |err| return oriel.ipc.fail("Could not read the known voices ({s}).", .{@errorName(err)});
        var out: std.ArrayList(VoiceInfo) = .empty;
        for (f.voices) |v| try out.append(arena, .{ .name = v.name, .meetings = v.meetings, .family = v.family });
        return out.items;
    }

    /// Remember a meeting's speaker as a known voice, under the speaker's
    /// name: later meetings label them by it.
    pub fn meetings_remember_voice(arena: std.mem.Allocator, args: struct { id: []const u8, speaker: []const u8 }) !Meeting {
        const root = try rootDir(arena);
        var m = try loadOrFail(arena, root, args.id);
        if (!m.editable() or busyWith(args.id)) return oriel.ipc.fail("Wait until the meeting is saved.", .{});
        const sp = for (m.speakers) |sp| {
            if (std.mem.eql(u8, sp.id, args.speaker)) break sp;
        } else return oriel.ipc.fail("No such speaker.", .{});
        if (sp.embedding.len == 0 or m.voiceFamily.len == 0) return oriel.ipc.fail("This speaker's voice wasn't analysed: run \"Find the speakers again\" first.", .{});
        const path = try voices.dataPath(arena);
        var f = voices.load(services.io(), arena, path) catch |err| return oriel.ipc.fail("Could not read the known voices ({s}).", .{@errorName(err)});
        f.voices = try voices.remember(arena, f.voices, sp.name, m.voiceFamily, sp.embedding);
        voices.save(services.io(), arena, path, f) catch |err| return oriel.ipc.fail("Could not save the voice ({s}).", .{@errorName(err)});
        const list = try arena.dupe(store.Speaker, m.speakers);
        for (list) |*x| if (std.mem.eql(u8, x.id, sp.id)) {
            x.voice = sp.name;
        };
        m.speakers = list;
        store.save(services.io(), arena, root, args.id, m) catch |err| return oriel.ipc.fail("Could not save the meeting ({s}).", .{@errorName(err)});
        log.info("voice \"{s}\" remembered", .{sp.name});
        return m;
    }

    pub fn meetings_forget_voice(arena: std.mem.Allocator, args: struct { name: []const u8 }) !void {
        const path = try voices.dataPath(arena);
        var f = voices.load(services.io(), arena, path) catch |err| return oriel.ipc.fail("Could not read the known voices ({s}).", .{@errorName(err)});
        f.voices = try voices.forget(arena, f.voices, args.name);
        voices.save(services.io(), arena, path, f) catch |err| return oriel.ipc.fail("Could not save the voices ({s}).", .{@errorName(err)});
    }
};

/// file:// URI of an absolute path, percent-encoding what isn't plain.
fn fileUri(arena: std.mem.Allocator, p: []const u8) ![:0]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "file://");
    if (builtin.os.tag == .windows) try out.append(arena, '/');
    for (p) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~', '/', ':' => try out.append(arena, c),
        '\\' => try out.append(arena, '/'),
        else => try out.print(arena, "%{X:0>2}", .{c}),
    };
    return out.toOwnedSliceSentinel(arena, 0);
}

test fileUri {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    if (builtin.os.tag != .windows)
        try std.testing.expectEqualStrings("file:///home/u/Docs%20x/M%C3%A9", try fileUri(arena.allocator(), "/home/u/Docs x/Mé"));
}
