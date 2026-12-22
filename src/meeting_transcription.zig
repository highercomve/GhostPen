//! Transcribe meeting audio and place words on the recording timeline.
const std = @import("std");
const oriel = @import("oriel");
const services = @import("app_services.zig");
const models = @import("models.zig");
const wav = @import("wav.zig");
const store = @import("meeting_store.zig");
const meeting_timing = @import("meeting_timing.zig");
const emitState = @import("meeting_ai.zig").emitState;
const log = std.log.scoped(.meetings);
const gpa = std.heap.smp_allocator;
const rate = models.sample_rate;

/// Transcription windows: 5 minutes, ending in the quietest moment of
/// their last 15 s.
const window_frames = rate * 300;
const search_frames = rate * 15;

/// Whisper over the whole recording, a track at a time: segments with
/// their times, "me" for the mic's.
pub fn transcribe(arena: std.mem.Allocator, root: []const u8, id: []const u8, m: *store.Meeting, model: []const u8, cancel: *const std.atomic.Value(bool)) !void {
    try ensureModel(arena, id, model);
    const f = try std.Io.Dir.cwd().openFile(services.io(), try store.path(arena, root, id, store.audio_name), .{});
    defer f.close(services.io());
    const i = try wav.info(services.io(), f);
    if (i.rate != rate) return error.UnsupportedFormat;
    const total = i.frames();
    var segs: std.ArrayList(store.Segment) = .empty;
    var language: []const u8 = "";
    const channels: u16 = @min(i.channels, 2);
    for (0..channels) |ch| {
        const speaker = if (ch == 1) store.me_id else "s1";
        var at: u64 = 0;
        while (at < total) {
            if (cancel.load(.acquire)) return error.Cancelled;
            const want = @min(window_frames, total - at);
            const samples = try wav.readChannel(services.io(), gpa, f, i, .{ .channel = @intCast(ch), .from = at, .count = want });
            defer gpa.free(samples);
            const len = if (at + want < total) store.quietCut(samples, samples.len - @min(search_frames, samples.len), rate / 10) else samples.len;
            const part = samples[0..len];
            if (!store.silent(part)) {
                var window_arena: std.heap.ArenaAllocator = .init(gpa);
                defer window_arena.deinit();
                const t = try models.transcribeSegmentsCancellable(services.io(), gpa, window_arena.allocator(), .{ .id = model, .samples = part, .language = m.language, .words = true }, cancel);
                if (language.len == 0 and t.language.len > 0) language = try arena.dupe(u8, t.language);
                const offset = @as(f64, @floatFromInt(at)) / rate;
                for (t.segments) |seg| {
                    if (std.mem.trim(u8, seg.text, " ").len == 0) continue;
                    const words = try meeting_timing.placeWords(arena, seg, offset, part);
                    try segs.append(arena, .{
                        // Whisper's segment times run on through the silence
                        // after a sentence: the words' are what was said.
                        .start = if (words.len > 0) words[0].start else seg.start + offset,
                        .end = if (words.len > 0) words[words.len - 1].end else seg.end + offset,
                        .speaker = speaker,
                        .text = try arena.dupe(u8, std.mem.trim(u8, seg.text, " ")),
                        .words = words,
                    });
                }
            }
            at += @max(len, 1);
            const done = @as(f64, @floatFromInt(ch * total + at)) / @as(f64, @floatFromInt(channels * total));
            emitState(id, "transcribing", done, "");
        }
    }
    if (cancel.load(.acquire)) return error.Cancelled;
    std.mem.sort(store.Segment, segs.items, {}, struct {
        fn before(_: void, a: store.Segment, b: store.Segment) bool {
            return a.start < b.start;
        }
    }.before);
    // Through speakers the mic hears the call: its lines echo the others'.
    const echoes = try store.dropEcho(arena, &segs, 2.0);
    if (echoes > 0) log.info("meeting {s}: {d} microphone lines were the others' audio (echo), dropped", .{ id, echoes });
    m.segments = segs.items;
    m.final = &.{};
    if (language.len > 0) m.language = language;
    m.model = model;
}

fn ensureModel(arena: std.mem.Allocator, id: []const u8, model: []const u8) !void {
    // Not on the device yet (a first meeting on a new phone): fetch it now,
    // with its progress on the meeting, rather than leave the recording untranscribed.
    if (!models.isDownloaded(services.io(), gpa, model)) {
        log.info("meeting {s}: downloading the whisper model {s} first", .{ id, model });
        const Report = struct {
            fn on(meeting_id: []const u8, p: models.Progress) void {
                if (p.total == 0) return;
                var buf: [96]u8 = undefined;
                const note = std.fmt.bufPrint(&buf, "Downloading the speech model ({d} of {d} MB)", .{ p.done / 1_000_000, p.total / 1_000_000 }) catch "Downloading the speech model";
                emitState(meeting_id, "transcribing", 0, note);
            }
        };
        var status: std.http.Status = .ok;
        models.download(services.io(), gpa, arena, .{ .id = model, .status_out = &status }, id, Report.on) catch |err| return switch (err) {
            error.Busy => oriel.ipc.fail("The speech model \"{s}\" isn't downloaded and another download is running: Redo once it's done.", .{model}),
            else => oriel.ipc.fail("Couldn't download the speech model \"{s}\" ({s}): Redo to try again.", .{ model, @errorName(err) }),
        };
    }
}
