//! Research's video mode: an import's result as one revision. The
//! transcript turns and frame descriptions become evidence blocks, the
//! revision is published, and only then do its pictures move from the
//! job's folder to where the blocks say they are.

const std = @import("std");
const builtin = @import("builtin");
const store = @import("research_store.zig");
const types = @import("research_video_types.zig");

const log = std.log.scoped(.research_video);
const Run = types.Run;
const Error = types.Error;
const Seg = types.Seg;
const Added = types.Added;

/// A described frame.
pub const Frame = struct {
    ms: u64,
    text: []const u8,
    /// The hex SHA-256 of the JPEG: what the frame is, for the revision's hash.
    sha: [64]u8,
    /// Where its picture is already, for one a saved revision has; "" = it
    /// waits in the job's folder.
    media: []const u8 = "",
};

pub const Frames = struct {
    described: []const Frame = &.{},
    sampled: usize = 0,
    /// Why frames (or some of them) are missing.
    skipped: []const []const u8 = &.{},
};

/// The folder in a job where frames wait for their revision: `<ms>.jpg` each.
pub const staged_frames = "frames";

// ---- the revision ----------------------------------------------------------------------

/// The evidence blocks of one import, in time order (a frame before the
/// speech that starts with it). A frame's `media` is where its picture
/// will be, relative to the research folder: `media/<folder>/<ms>.jpg`.
pub fn buildBlocks(arena: std.mem.Allocator, turns: []const Seg, frames: []const Frame, folder: []const u8) error{OutOfMemory}![]store.Block {
    const blocks = try arena.alloc(store.Block, turns.len + frames.len);
    var t: usize = 0;
    var f: usize = 0;
    var offset: usize = 0;
    for (blocks) |*block| {
        const frame_next = f < frames.len and (t >= turns.len or frames[f].ms <= turns[t].start_ms);
        if (frame_next) {
            block.* = .{
                .kind = .frame,
                .provenance = .generated,
                .start_ms = @as(i64, @intCast(frames[f].ms)),
                .text = frames[f].text,
                .media = if (frames[f].media.len > 0) frames[f].media else try frameMedia(arena, folder, frames[f].ms),
                .start = offset,
                .end = offset + frames[f].text.len,
            };
            f += 1;
        } else {
            const turn = turns[t];
            block.* = .{
                .kind = .transcript,
                .provenance = .automated,
                .start_ms = @as(i64, @intCast(turn.start_ms)),
                .end_ms = @as(i64, @intCast(turn.end_ms)),
                .speaker = turn.speaker,
                .text = turn.text,
                .start = offset,
                .end = offset + turn.text.len,
            };
            t += 1;
        }
        offset = block.end + 1;
    }
    std.debug.assert(t == turns.len and f == frames.len);
    return blocks;
}

/// The blocks as the revision's hash sees them: each frame by its
/// picture's bytes, not by where the file lies. The same video imported
/// again is then the same revision; a changed picture is a new one.
/// `frames` are in the blocks' order.
pub fn identityBlocks(arena: std.mem.Allocator, blocks: []const store.Block, frames: []const Frame) error{OutOfMemory}![]store.Block {
    const same = try arena.dupe(store.Block, blocks);
    var f: usize = 0;
    for (same) |*block| {
        if (block.kind != .frame) continue;
        block.media = try arena.dupe(u8, &frames[f].sha);
        f += 1;
    }
    std.debug.assert(f == frames.len);
    return same;
}

/// The folder, in the research folder, that holds every revision's frames.
pub const media_root = "media";

/// A frame's `media`: `media/<folder>/<ms>.jpg`, with `/` on every
/// platform, relative to the research folder. Never a path of this computer.
pub fn frameMedia(arena: std.mem.Allocator, folder: []const u8, ms: u64) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, media_root ++ "/{s}/{d}.jpg", .{ folder, ms });
}

fn isMediaName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '.') return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

/// The file a frame's `media` names, under `research_dir`; null for
/// anything that isn't `media/<folder>/<file>` (a path elsewhere, `..`).
pub fn mediaPath(arena: std.mem.Allocator, research_dir: []const u8, media: []const u8) error{OutOfMemory}!?[]const u8 {
    var parts = std.mem.splitScalar(u8, media, '/');
    const root = parts.next() orelse return null;
    const folder = parts.next() orelse return null;
    const file = parts.next() orelse return null;
    if (parts.next() != null or !std.mem.eql(u8, root, media_root) or !isMediaName(folder) or !isMediaName(file)) return null;
    return try std.fs.path.join(arena, &.{ research_dir, media_root, folder, file });
}

/// Put a published revision's pictures where its blocks say they are: the
/// job's `frames` folder becomes `media/<folder>` in one rename, and a
/// download to keep goes in beside them. The folder is the job's random id,
/// so nothing another revision points at is ever replaced or removed; a
/// folder already there is an error, not a target.
fn install(run: Run, p: Publication, keep: ?[]const u8) !void {
    const io = run.io;
    const arena = run.arena;
    // Frames taken over from the revision before stay where they are.
    var frames: usize = 0;
    for (p.frames.described) |frame| frames += @intFromBool(frame.media.len == 0);
    if (frames == 0 and keep == null) return;
    const root = try std.fs.path.join(arena, &.{ p.research_dir, media_root });
    try std.Io.Dir.cwd().createDirPath(io, root);
    const final = try std.fs.path.join(arena, &.{ root, p.job_id });
    if (std.Io.Dir.cwd().access(io, final, .{})) return error.PathAlreadyExists else |_| {}
    const staged = try std.fs.path.join(arena, &.{ p.job_dir, staged_frames });
    if (frames > 0) {
        try std.Io.Dir.renameAbsolute(staged, final, io);
    } else try std.Io.Dir.cwd().createDirPath(io, final);
    if (keep) |file| {
        const kept = try std.fmt.allocPrint(arena, "{s}{c}source{s}", .{ final, std.fs.path.sep, std.fs.path.extension(file) });
        try std.Io.Dir.renameAbsolute(file, kept, io);
    }
}

/// What the revision's `meta` records about how it was made.
pub const Meta = struct {
    source: []const u8,
    video_id: []const u8,
    title: []const u8,
    uploader: []const u8,
    upload_date: []const u8,
    license: []const u8,
    duration_ms: u64,
    ytdlp_version: []const u8,
    whisper_model: []const u8,
    vision_model: []const u8,
    frames_sampled: usize,
    frames_described: usize,
    /// The downloaded media kept on disk, relative to the research folder
    /// ("" = deleted after processing).
    media_file: []const u8,
    skipped: []const []const u8,
};

/// What made a revision, from its `meta`; empty where it doesn't say.
pub const Made = struct { whisper_model: []const u8 = "", vision_model: []const u8 = "", frames_sampled: usize = 0 };

pub fn madeWith(arena: std.mem.Allocator, meta: []const u8) Made {
    return std.json.parseFromSliceLeaky(Made, arena, meta, .{ .ignore_unknown_fields = true }) catch .{};
}

/// A revision's `meta` for its frames described again by `vision_model`;
/// one that can't be read stays as it is.
pub fn rewordedMeta(arena: std.mem.Allocator, old: []const u8, vision_model: []const u8, skipped: []const []const u8) error{OutOfMemory}![]const u8 {
    var meta = std.json.parseFromSliceLeaky(Meta, arena, old, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => old,
    };
    meta.vision_model = vision_model;
    meta.skipped = skipped;
    return std.json.Stringify.valueAlloc(arena, meta, .{});
}

// ---- the library -----------------------------------------------------------------------

pub const Settings = struct {
    ytdlp_path: []const u8 = "",
    keep_media: bool = false,
};

/// The `ytdlp_path` Research setting ("" = find it on PATH).
pub fn ytdlpPathSetting(db: store.Store, arena: std.mem.Allocator) ![]const u8 {
    return (try db.setting(arena, "ytdlp_path")) orelse "";
}

pub fn loadSettings(db: store.Store, arena: std.mem.Allocator) !Settings {
    const keep = (try db.setting(arena, "keep_media")) orelse "";
    return .{
        .ytdlp_path = try ytdlpPathSetting(db, arena),
        .keep_media = std.mem.eql(u8, keep, "true") or std.mem.eql(u8, keep, "1"),
    };
}

/// The research library, opened to write (its folder made when new).
pub fn openStore(run: Run) Error!store.Store {
    const db_path = run.opts.db_path;
    if (std.fs.path.dirname(db_path)) |dir| std.Io.Dir.cwd().createDirPath(run.io, dir) catch
        return run.fail(.failed, "The research library's folder couldn't be created.");
    return store.Store.open(db_path, null) catch |err|
        run.failFmt(.failed, "The research library couldn't be opened ({s}).", .{@errorName(err)});
}

/// The source of an import, once acquired.
pub const Source = struct {
    youtube: bool,
    media_path: []const u8,
    submitted: []const u8,
    canonical: []const u8,
    title: []const u8,
    video_id: []const u8 = "",
    uploader: []const u8 = "",
    upload_date: []const u8 = "",
    license: []const u8 = "",
    ytdlp_version: []const u8 = "",
};

/// Everything one import made, ready to publish.
pub const Publication = struct {
    /// The folder the library lies in.
    research_dir: []const u8,
    /// The import's working folder, and its random id: the name of the
    /// revision's media folder.
    job_dir: []const u8,
    job_id: []const u8,
    source: Source,
    duration_ms: u64,
    turns: []const Seg,
    /// What made the turns.
    whisper_model: []const u8,
    /// What made the frames' descriptions.
    vision_model: []const u8,
    frames: Frames,
    settings: Settings,
    /// What the import left out, and why: this step may add to it.
    skipped: *std.ArrayList([]const u8),
};

/// What the revision's `meta` says: how it was made, and with what.
fn metaJson(run: Run, p: Publication, keep: ?[]const u8) Error![]const u8 {
    const arena = run.arena;
    const source = p.source;
    return std.json.Stringify.valueAlloc(arena, Meta{
        .source = if (source.youtube) "youtube" else "file",
        .video_id = source.video_id,
        .title = source.title,
        .uploader = source.uploader,
        .upload_date = source.upload_date,
        .license = source.license,
        .duration_ms = p.duration_ms,
        .ytdlp_version = source.ytdlp_version,
        .whisper_model = if (p.turns.len > 0) p.whisper_model else "",
        .vision_model = if (p.frames.described.len > 0) p.vision_model else "",
        .frames_sampled = p.frames.sampled,
        .frames_described = p.frames.described.len,
        .media_file = if (keep) |kept| try std.fmt.allocPrint(arena, media_root ++ "/{s}/source{s}", .{ p.job_id, std.fs.path.extension(kept) }) else "",
        .skipped = p.skipped.items,
    }, .{});
}

/// Publish the import as one revision, then put its pictures in place.
pub fn publish(run: Run, p: Publication) Error!Added {
    const arena = run.arena;
    const opts = run.opts;
    const source = p.source;
    if (run.cancelled()) return run.stopped();
    opts.sink.emit(.{ .stage = .publishing });
    const blocks = try buildBlocks(arena, p.turns, p.frames.described, p.job_id);
    // A download the user asked to keep goes beside its frames.
    const keep: ?[]const u8 = if (source.youtube and p.settings.keep_media) source.media_path else null;
    const meta = try metaJson(run, p, keep);
    const published = blk: {
        var db = try openStore(run);
        defer db.close();
        db.fail_after_evidence = opts.fail_after_evidence;
        break :blk db.publish(opts.collection, .{
            .submitted_url = source.submitted,
            .canonical_url = source.canonical,
            .final_url = source.canonical,
            .title = source.title,
            .blocks = blocks,
            .original_blocks = try identityBlocks(arena, blocks, p.frames.described),
            .renewed = opts.again != null,
            .meta = meta,
        }) catch |err| return run.failFmt(.failed, "The import couldn't be saved ({s}).", .{@errorName(err)});
    };
    if (opts.after_commit) |hook| hook();
    // Only now, with the revision committed, do its pictures take their
    // place: an import that fails before here leaves `media` as it was.
    // The same content as the current revision wrote nothing, so its
    // pictures stay the ones already there.
    if (published.new_revision) install(run, p, keep) catch |err| {
        log.warn("installing media for revision {d}: {s}", .{ published.revision_id, @errorName(err) });
        try p.skipped.append(arena, try std.fmt.allocPrint(arena, "pictures: the frames{s} couldn't be moved into the library ({s}); their descriptions are saved", .{ if (keep != null) " and the download" else "", @errorName(err) }));
    };
    return .{
        .published = published,
        .title = source.title,
        .transcript_blocks = p.turns.len,
        .frames_described = p.frames.described.len,
        .skipped = p.skipped.items,
    };
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "buildBlocks: transcript and frame blocks in time order, with their provenance" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const turns = [_]Seg{
        .{ .start_ms = 1_000, .end_ms = 5_000, .speaker = "Speaker 1", .text = "Hello." },
        .{ .start_ms = 9_000, .end_ms = 12_000, .speaker = "Speaker 2", .text = "Thanks." },
    };
    const frames = [_]Frame{
        .{ .ms = 1_000, .text = "A title card.", .sha = @splat('a') },
        .{ .ms = 20_000, .text = "A chart.", .sha = @splat('b') },
    };
    const blocks = try buildBlocks(a, &turns, &frames, "0123456789abcdef");
    try testing.expectEqual(@as(usize, 4), blocks.len);
    const kinds = [_]store.Kind{ .frame, .transcript, .transcript, .frame };
    for (blocks, kinds) |block, kind| try testing.expectEqual(kind, block.kind);
    try testing.expectEqual(store.Provenance.generated, blocks[0].provenance);
    try testing.expectEqual(@as(?i64, 1_000), blocks[0].start_ms);
    try testing.expectEqual(@as(?i64, null), blocks[0].end_ms);
    try testing.expectEqual(store.Provenance.automated, blocks[1].provenance);
    try testing.expectEqualStrings("Speaker 1", blocks[1].speaker);
    try testing.expectEqual(@as(?i64, 5_000), blocks[1].end_ms);
    try testing.expectEqualStrings("A chart.", blocks[3].text);
    // Offsets run on as if the texts were joined by a newline.
    try testing.expectEqual(@as(usize, 0), blocks[0].start);
    for (blocks[1..], blocks[0 .. blocks.len - 1]) |block, before| {
        try testing.expectEqual(before.end + 1, block.start);
        try testing.expectEqual(block.text.len, block.end - block.start);
    }
    // A frame's media is a name inside the research folder, never a path
    // of this computer; only such names resolve to a file.
    try testing.expectEqualStrings("media/0123456789abcdef/1000.jpg", blocks[0].media);
    try testing.expectEqualStrings("media/0123456789abcdef/20000.jpg", blocks[3].media);
    try testing.expectEqualStrings("", blocks[1].media);
    const research = if (builtin.os.tag == .windows) "C:\\data\\Research" else "/data/Research";
    const file = (try mediaPath(a, research, blocks[0].media)).?;
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ research, "media", "0123456789abcdef", "1000.jpg" }), file);
    for ([_][]const u8{ "", "/etc/passwd", "media/../../etc/passwd", "media/a/../b.jpg", "media/a/b/c.jpg", "other/a/b.jpg", "media/a", "media/.hidden/1.jpg", "media/a/b c.jpg" }) |bad|
        try testing.expectEqual(@as(?[]const u8, null), try mediaPath(a, research, bad));
    // The revision's hash sees the picture's bytes, not where the file is:
    // another job's folder is the same content, another picture isn't.
    const elsewhere = try buildBlocks(a, &turns, &frames, "fedcba9876543210");
    try testing.expectEqualStrings(&store.contentHash(try identityBlocks(a, blocks, &frames)), &store.contentHash(try identityBlocks(a, elsewhere, &frames)));
    var repainted = frames;
    repainted[1].sha = @splat('c');
    try testing.expect(!std.mem.eql(u8, &store.contentHash(try identityBlocks(a, blocks, &frames)), &store.contentHash(try identityBlocks(a, blocks, &repainted))));
}
