//! `ghostpen research …`: the evidence store from a terminal, without the
//! GUI. Images and video frames use the selected AI profile. Embeddings
//! come from the running GhostPen model service (src/research_embed.zig).
//! Video transcription uses the whisper runner and speaker model.
//!
//!   add <url|file>     capture a page or a document into a collection
//!   add-video <url|file>  a YouTube video or a media file: transcript and frames
//!   embed              make the vectors that are missing
//!   search <query>     search, for people
//!   grant / revoke     let MCP clients read a collection, or stop them
//!   mcp                the read-only MCP server on stdio (src/research_mcp.zig)
//!   bench              time the exact vector scan on a scratch database
//!
//! `add`, `add-video`, `describe`, `embed`, `grant` and `revoke` are the only writers of the database.

const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const capture = @import("research_capture.zig");
const mcp = @import("research_mcp.zig");
const embed = @import("research_embed.zig");
const sqlite = @import("sqlite.zig");
const video = @import("research_video.zig");
const topics = @import("research_topics.zig");
const images = @import("research_images.zig");
const whisper = @import("models.zig");

const usage =
    \\Usage: ghostpen research add <url|file> [--collection NAME]
    \\       ghostpen research add-video [--collection NAME] [--] <youtube-url|file>
    \\       ghostpen research describe [--collection ID_OR_NAME]
    \\       ghostpen research embed [--collection NAME]
    \\       ghostpen research search <query...> [--collection NAME] [--limit N]
    \\                                [--mode auto|keyword|hybrid]
    \\       ghostpen research grant <collection>
    \\       ghostpen research revoke <collection>
    \\       ghostpen research mcp [--collection ID_OR_NAME]...
    \\       ghostpen research bench [--chunks N]
    \\
    \\add      Read a public web page, or a local HTML/Markdown/text file, into
    \\         the evidence store (collection "default" unless named), and
    \\         embed it when GhostPen is running.
    \\add-video
    \\         Make a YouTube video (downloaded with your yt-dlp; only videos
    \\         you are allowed to download) or a local video/audio file
    \\         searchable: its speech as a transcript with speakers and times,
    \\         and its frames as described by the vision profile chosen in
    \\         Research settings. Needs
    \\         ffmpeg.
    \\describe Describe missing page images with the selected vision profile.
    \\embed    Make the vectors that are missing (everything, or one collection)
    \\         with the running GhostPen's embedding model.
    \\search   Search everything saved (or one collection) from the terminal:
    \\         by keyword and meaning when it can (auto), else by keyword.
    \\grant    Let MCP clients read a collection; revoke takes that away.
    \\mcp      Serve read-only search over stdio (MCP, JSON-RPC per line) for the
    \\         granted collections, or only those named with --collection.
    \\bench    Time the exact vector scan over N chunks (10000) in a scratch
    \\         database beside the real one, which is not touched.
    \\
    \\The database is <data dir>/GhostPen/Research/research.db, or the file
    \\GHOSTPEN_RESEARCH_DB names.
    \\
;

const Command = enum { add, @"add-video", describe, embed, search, grant, revoke, mcp, bench };
const Mode = enum { auto, keyword, hybrid };

const Args = struct {
    command: Command = .search,
    positional: std.ArrayList([]const u8) = .empty,
    collections: std.ArrayList([]const u8) = .empty,
    limit: usize = 10,
    mode: Mode = .auto,
    chunks: usize = 10_000,
};

/// What a command line turned out to be.
const Parsed = union(enum) {
    run: Args,
    /// `--help`, or no command (`exit` 2 then).
    help: u8,
    /// A sentence for the user; the usage follows it.
    bad: []const u8,
};

/// `args` are the words after `ghostpen research`.
fn parse(arena: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}!Parsed {
    if (args.len == 0) return .{ .help = 2 };
    if (isHelp(args[0])) return .{ .help = 0 };
    var parsed: Args = .{};
    parsed.command = std.meta.stringToEnum(Command, args[0]) orelse
        return .{ .bad = try std.fmt.allocPrint(arena, "unknown research command: {s}", .{args[0]}) };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        // `--` ends the options: what follows is taken as it is (a file
        // named `--limit`, a path that starts with a dash).
        if (std.mem.eql(u8, arg, "--")) {
            try parsed.positional.appendSlice(arena, args[i + 1 ..]);
            break;
        }
        if (isHelp(arg)) return .{ .help = 0 };
        const Option = enum { @"--collection", @"--limit", @"--mode", @"--chunks" };
        const option = std.meta.stringToEnum(Option, arg) orelse {
            if (std.mem.startsWith(u8, arg, "--")) return .{ .bad = try std.fmt.allocPrint(arena, "unknown option: {s}", .{arg}) };
            try parsed.positional.append(arena, arg);
            continue;
        };
        i += 1;
        if (i >= args.len) return .{ .bad = try std.fmt.allocPrint(arena, "{s} needs a value", .{arg}) };
        const value = args[i];
        switch (option) {
            .@"--collection" => try parsed.collections.append(arena, value),
            .@"--limit" => parsed.limit = std.fmt.parseInt(usize, value, 10) catch return .{ .bad = "--limit takes a number" },
            .@"--chunks" => parsed.chunks = std.fmt.parseInt(usize, value, 10) catch return .{ .bad = "--chunks takes a number" },
            .@"--mode" => parsed.mode = std.meta.stringToEnum(Mode, value) orelse return .{ .bad = "--mode takes auto, keyword or hybrid" },
        }
    }
    return .{ .run = parsed };
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

/// The one collection a command names, the default when it names none;
/// null (and why) when the name can't be a collection's.
fn collectionName(args: Args, why: *[]const u8) ?[]const u8 {
    if (args.collections.items.len > 1) {
        why.* = "takes one --collection";
        return null;
    }
    const name = if (args.collections.items.len == 1) args.collections.items[0] else store.default_collection;
    if (store.nameProblem(name)) |problem| {
        why.* = switch (problem) {
            .length => "a collection name has 1 to 100 characters",
            // Numbers are collection IDs wherever a collection is named.
            .number => "a collection name can't be a number",
        };
        return null;
    }
    return name;
}

/// What the commands that use GhostPen's models (`add`, `add-video`,
/// `describe`) need from the app around them. `main.zig` fills it in: this
/// file stays a front end over the store and never imports the app.
pub const Host = struct {
    /// Load what the desktop app loads at startup (settings, model folders).
    prepareFn: *const fn (init: std.process.Init, arena: std.mem.Allocator) void,
    /// The AI profile Research describes images with, or null.
    visionProfileFn: *const fn (arena: std.mem.Allocator, db: store.Store) anyerror!?@import("research_vision.zig").Profile,
    /// The models for one video import (`describe_frames`).
    videoEnginesFn: *const fn (arena: std.mem.Allocator, describe_frames: bool) anyerror!video.Real,
};

pub fn run(init: std.process.Init, gpa: std.mem.Allocator, version: []const u8, args: []const [:0]const u8, host: Host) u8 {
    const arena = init.arena.allocator();
    const words = arena.alloc([]const u8, args.len) catch return oom();
    for (words, args) |*word, arg| word.* = arg;
    const parsed = switch (parse(arena, words) catch return oom()) {
        .run => |a| a,
        .help => |exit| {
            std.debug.print("{s}", .{usage});
            return exit;
        },
        .bad => |message| return bad("{s}", .{message}),
    };

    const path = databasePath(gpa, arena, init.environ_map) catch |err|
        return failed("cannot locate the research database: {s}", .{@errorName(err)});

    return switch (parsed.command) {
        .add => add(init, gpa, path, parsed, host),
        .@"add-video" => addVideo(init, gpa, path, parsed, host),
        .describe => describeMissing(init, gpa, path, parsed, host),
        .embed => embedMissing(init, gpa, path, parsed),
        .search => search(init, gpa, path, parsed),
        .grant => setGrant(init, path, parsed, true),
        .revoke => setGrant(init, path, parsed, false),
        .mcp => serve(init, gpa, path, version, parsed),
        .bench => bench(init, path, parsed),
    };
}

fn bad(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print("error: " ++ fmt ++ "\n{s}", args ++ .{usage});
    return 2;
}

fn failed(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print("error: " ++ fmt ++ "\n", args);
    return 1;
}

fn oom() u8 {
    return failed("out of memory", .{});
}

pub fn databasePath(gpa: std.mem.Allocator, arena: std.mem.Allocator, env: *const std.process.Environ.Map) ![:0]const u8 {
    if (env.get("GHOSTPEN_RESEARCH_DB")) |forced| if (forced.len > 0) return store.dbPath(arena, forced, "");
    const data_dir = try oriel.paths.appData(gpa, .{ .name = "GhostPen" });
    defer gpa.free(data_dir);
    return store.dbPath(arena, null, data_dir);
}

/// The writer's connection; the database's folder is created when missing.
fn openWriter(io: std.Io, path: [:0]const u8) ?store.Store {
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch |err| {
            _ = failed("cannot create {s}: {s}", .{ dir, @errorName(err) });
            return null;
        };
    }
    var diag: sqlite.OpenDiag = .{};
    return store.Store.open(path, &diag) catch |err| {
        _ = failed("cannot open the research database {s}: {s} {s}", .{ path, @errorName(err), diag.message() });
        return null;
    };
}

fn add(init: std.process.Init, gpa: std.mem.Allocator, path: [:0]const u8, args: Args, host: Host) u8 {
    if (args.positional.items.len != 1) return bad("add takes one link or file", .{});
    var why: []const u8 = "";
    const collection = collectionName(args, &why) orelse return bad("add: {s}", .{why});

    const home = init.environ_map.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME");
    var diag: capture.Diag = .{};
    var captured = capture.capture(init.io, gpa, init.arena.allocator(), home, args.positional.items[0], &diag) catch |err| switch (err) {
        error.OutOfMemory => return oom(),
        error.AiFailed => return failed("{s}", .{diag.message}),
    };

    const db = openWriter(init.io, path) orelse return 1;
    defer db.close();
    const arena = init.arena.allocator();
    const model = if (captured.original_blocks != null)
        host.visionProfileFn(arena, db) catch null
    else
        null;
    const report = images.enrich(.{ .io = init.io, .gpa = gpa, .env = init.environ_map, .cache_dir = images.cacheDir(arena, path) catch return oom() }, arena, model, &captured, .{}) catch return oom();
    const published = db.publish(collection, captured) catch |err|
        return failed("cannot save the capture: {s} ({s})", .{ @errorName(err), db.errmsg() });
    if (published.new_revision) {
        std.debug.print("Added \"{s}\": {d} passages (source {d}, revision {d}, collection \"{s}\")\n", .{
            captured.title, published.evidence_count, published.source_id, published.revision_id, collection,
        });
    } else {
        std.debug.print("Unchanged \"{s}\": same content as revision {d} (source {d}, collection \"{s}\")\n", .{
            captured.title, published.revision_id, published.source_id, collection,
        });
    }
    std.debug.print("Described images: {d}\n", .{report.described_images});
    for (report.skipped_images) |skip| std.debug.print("Skipped image {d}: {s}\n", .{ skip.figure, skip.reason });
    // The capture is saved and searchable by keyword whatever happens next.
    suggestTopics(init, gpa, path, db, published.source_id, host);
    const scope = (db.everything(arena) catch return 0).only(published.collection_id);
    _ = embedScope(init, gpa, db, scope);
    return 0;
}

/// The topics of a source that never had any, as the desktop app does it
/// after an import. A failure is only said: the source is saved.
fn suggestTopics(init: std.process.Init, gpa: std.mem.Allocator, path: [:0]const u8, db: store.Store, source_id: i64, host: Host) void {
    const arena = init.arena.allocator();
    if (!(topics.automatic(db, arena) catch return) or !(topics.untouched(db.db, source_id) catch return)) return;
    const profile = (host.visionProfileFn(arena, db) catch null) orelse return;
    var diag: @import("ai.zig").Diag = .{};
    _ = topics.suggest(init.io, gpa, arena, path, source_id, profile, &diag) catch |err|
        return std.debug.print("No topics: {s}\n", .{if (diag.message.len > 0) diag.message else @errorName(err)});
    std.debug.print("Topics:", .{});
    for (topics.ofSource(db.db, arena, source_id) catch return, 0..) |topic, i|
        std.debug.print("{s} {s}", .{ if (i == 0) "" else ",", topic.name });
    std.debug.print("\n", .{});
}

/// Print a video import's stages as they come (percentages every 10).
fn printStage(_: ?*anyopaque, event: video.Event) void {
    const S = struct {
        var last: ?video.Event = null;
    };
    const label = switch (event.stage) {
        .acquiring => "Downloading",
        .probing => "Reading the media",
        .transcribing => "Transcribing",
        .diarizing => "Telling the speakers apart",
        .describing => "Describing frames",
        .publishing => "Saving",
    };
    if (event.stage == .describing) return std.debug.print("{s} {d}/{d}\n", .{ label, event.index, event.total });
    const tenth: ?u8 = if (event.percent) |p| p / 10 else null;
    if (S.last) |last| {
        const last_tenth: ?u8 = if (last.percent) |p| p / 10 else null;
        if (last.stage == event.stage and last_tenth == tenth) return;
    }
    S.last = event;
    if (tenth) |t| std.debug.print("{s} {d}%\n", .{ label, @as(u32, t) * 10 }) else std.debug.print("{s}\n", .{label});
}

/// `ghostpen research add-video`: the same pipeline as the desktop app's,
/// with this process's own whisper runner.
fn addVideo(init: std.process.Init, gpa: std.mem.Allocator, path: [:0]const u8, args: Args, host: Host) u8 {
    const arena = init.arena.allocator();
    if (args.positional.items.len != 1) return bad("add-video takes one YouTube link or media file", .{});
    var why: []const u8 = "";
    const collection = collectionName(args, &why) orelse return bad("add-video: {s}", .{why});

    host.prepareFn(init, arena);
    defer whisper.unload(init.io);

    var real = host.videoEnginesFn(arena, true) catch |err| return switch (err) {
        error.CommandFailed => failed("{s}", .{oriel.ipc.errorText(err)}),
        else => failed("cannot set up the models: {s}", .{@errorName(err)}),
    };
    var diag: video.Diag = .{};
    const added = video.addVideo(init.io, gpa, arena, real.engines(), .{
        .db_path = path,
        .input = args.positional.items[0],
        .collection = collection,
        .env = init.environ_map,
        .sink = .{ .emitFn = printStage },
    }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return oom(),
        error.VideoFailed => return failed("{s} ({s})", .{ diag.message, @tagName(diag.failure) }),
    };
    const saved = added.published;
    std.debug.print("{s} \"{s}\": {d} transcript passage{s}, {d} frame{s} described (source {d}, revision {d}, collection \"{s}\")\n", .{
        if (saved.new_revision) "Added" else "Unchanged", added.title,
        added.transcript_blocks,                          plural(added.transcript_blocks),
        added.frames_described,                           plural(added.frames_described),
        saved.source_id,                                  saved.revision_id,
        collection,
    });
    for (added.skipped) |reason| std.debug.print("Left out: {s}.\n", .{reason});
    const db = openWriter(init.io, path) orelse return 0;
    defer db.close();
    suggestTopics(init, gpa, path, db, saved.source_id, host);
    const scope = (db.everything(arena) catch return 0).only(saved.collection_id);
    _ = embedScope(init, gpa, db, scope);
    return 0;
}

/// Embed what `scope` is missing and say how it went; false when vectors
/// are still pending (never an error of the command that saved a capture).
fn describeMissing(init: std.process.Init, gpa: std.mem.Allocator, path: [:0]const u8, args: Args, host: Host) u8 {
    if (args.positional.items.len != 0 or args.collections.items.len > 1)
        return bad("describe takes only an optional --collection", .{});
    const db = openWriter(init.io, path) orelse return 1;
    defer db.close();
    const arena = init.arena.allocator();
    var scope = db.everything(arena) catch return failed("cannot read collections", .{});
    if (args.collections.items.len == 1) {
        const id = (db.collectionId(args.collections.items[0]) catch return failed("cannot read collection", .{})) orelse
            return failed("collection does not exist", .{});
        scope = scope.only(id);
    }
    const model = host.visionProfileFn(arena, db) catch null;
    const report = images.describeMissing(.{ .io = init.io, .gpa = gpa, .env = init.environ_map, .cache_dir = images.cacheDir(arena, path) catch return oom() }, arena, db, scope, null, model) catch |err| switch (err) {
        error.VisionUnavailable => return failed("choose an available AI profile in Research settings", .{}),
        else => return failed("cannot describe missing images: {s}", .{@errorName(err)}),
    };
    std.debug.print("Described images: {d}. Skipped: {d}.\n", .{ report.described, report.skipped });
    if (report.described > 0) _ = embedScope(init, gpa, db, scope);
    return 0;
}

fn embedScope(init: std.process.Init, gpa: std.mem.Allocator, db: store.Store, scope: store.Scope) bool {
    const arena = init.arena.allocator();
    var service: embed.ServiceEmbedder = .{ .io = init.io, .gpa = gpa, .env = init.environ_map, .timeout_ms = embed.ServiceEmbedder.index_timeout_ms };
    var diag: embed.Diag = .{};
    const progress = embed.index(db, gpa, arena, service.embedder(), scope, &diag) catch |err| {
        switch (err) {
            error.EmbedUnavailable => std.debug.print("Vectors pending ({s}). Keyword search works; run `ghostpen research embed` when GhostPen is running.\n", .{
                if (diag.message.len > 0) diag.message else "embeddings unavailable",
            }),
            error.EmbedFailed, error.EmbedTooLong => std.debug.print("Vectors pending: {s}. Keyword search works.\n", .{
                if (diag.message.len > 0) diag.message else "the embedding model refused the text",
            }),
            else => std.debug.print("Vectors pending: {s} ({s}). Keyword search works.\n", .{ @errorName(err), db.errmsg() }),
        }
        return false;
    };
    const model = if (progress.generation) |g| g.manifest.model else "";
    std.debug.print("Embedded {d} passage{s} ({d} chunk{s}) with {s}", .{
        progress.blocks, plural(progress.blocks), progress.chunks, plural(progress.chunks), model,
    });
    if (progress.resplit > 0) std.debug.print("; {d} too long for the model, cut again", .{progress.resplit});
    if (progress.failed > 0) std.debug.print("; {d} passage{s} the model failed on, left keyword-only", .{ progress.failed, if (progress.failed == 1) "" else "s" });
    if (progress.discarded > 0) std.debug.print("; {d} dropped (their page was captured again meanwhile)", .{progress.discarded});
    std.debug.print(".\n", .{});
    if (!progress.active) std.debug.print(
        "The embedding model changed: search keeps using the earlier vectors until everything is embedded again (`ghostpen research embed`).\n",
        .{},
    );
    return progress.active;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// What a command reads: every collection, granted or not (this is the
/// user's own terminal), or the one `--collection` names. Null, after
/// saying why, when that can't be read.
fn commandScope(db: store.Store, arena: std.mem.Allocator, args: Args) ?store.Scope {
    const scope = db.everything(arena) catch |err| {
        _ = failed("{s} ({s})", .{ @errorName(err), db.errmsg() });
        return null;
    };
    if (args.collections.items.len != 1) return scope;
    const name = args.collections.items[0];
    const id = db.collectionId(name) catch |err| {
        _ = failed("{s} ({s})", .{ @errorName(err), db.errmsg() });
        return null;
    };
    return scope.only(id orelse {
        _ = failed("no collection named \"{s}\"", .{name});
        return null;
    });
}

/// `ghostpen research embed`: backfill the vectors.
fn embedMissing(init: std.process.Init, gpa: std.mem.Allocator, path: [:0]const u8, args: Args) u8 {
    const arena = init.arena.allocator();
    if (args.positional.items.len != 0) return bad("embed takes only --collection", .{});
    if (args.collections.items.len > 1) return bad("embed takes one --collection", .{});
    const db = openWriter(init.io, path) orelse return 1;
    defer db.close();
    const scope = commandScope(db, arena, args) orelse return 1;
    const done = embedScope(init, gpa, db, scope);
    const cover = db.coverage(arena, scope) catch |err| return failed("{s} ({s})", .{ @errorName(err), db.errmsg() });
    std.debug.print("{d} passage{s} searchable by meaning, {d} pending.\n", .{ cover.embedded, plural(@intCast(cover.embedded)), cover.pending });
    return if (done) 0 else 1;
}

/// The model service as the MCP server's (and `search`'s) query embedder.
fn embedQuery(ctx: ?*anyopaque, arena: std.mem.Allocator, query: []const u8) ?store.QueryVector {
    const service: *embed.ServiceEmbedder = @ptrCast(@alignCast(ctx.?));
    var diag: embed.Diag = .{};
    const vector = embed.embedQuery(service.embedder(), arena, query, &diag) catch return null;
    if (vector == null and diag.message.len > 0) std.debug.print("ghostpen research: no query embedding: {s}\n", .{diag.message});
    return vector;
}

fn search(init: std.process.Init, gpa: std.mem.Allocator, path: [:0]const u8, args: Args) u8 {
    const arena = init.arena.allocator();
    if (args.positional.items.len == 0) return bad("search takes a query", .{});
    if (args.collections.items.len > 1) return bad("search takes one --collection", .{});
    const query = std.mem.join(arena, " ", args.positional.items) catch return oom();

    var diag: sqlite.OpenDiag = .{};
    const db = store.Store.openReadOnly(path, &diag) catch |err| switch (err) {
        error.SqliteCantOpen => return failed("nothing saved yet ({s}): add a page with `ghostpen research add <url|file>`", .{path}),
        else => return failed("cannot open the research database {s}: {s} {s}", .{ path, @errorName(err), diag.message() }),
    };
    defer db.close();

    const scope = commandScope(db, arena, args) orelse return 1;
    var service: embed.ServiceEmbedder = .{ .io = init.io, .gpa = gpa, .env = init.environ_map, .timeout_ms = embed.ServiceEmbedder.query_timeout_ms };
    const found: store.Search = blk: {
        if (args.mode == .keyword) break :blk .{
            .hits = db.search(arena, scope, query, args.limit) catch |err|
                return failed("search failed: {s} ({s})", .{ @errorName(err), db.errmsg() }),
            .mode = .keyword,
        };
        // The model is asked only when there are vectors to compare with.
        const has_vectors = (db.activeGeneration(arena) catch null) != null;
        const query_vector = if (has_vectors) embedQuery(&service, arena, query) else null;
        break :blk db.searchHybrid(arena, scope, query, query_vector, args.limit) catch |err|
            return failed("search failed: {s} ({s})", .{ @errorName(err), db.errmsg() });
    };
    if (found.fallback != .none) std.debug.print("Note: {s}.\n", .{found.fallback.message()});

    var buf: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const w = &out.interface;
    print(w, found.hits) catch |err| return failed("cannot write the results: {s}", .{@errorName(err)});
    return 0;
}

fn print(w: *std.Io.Writer, hits: []const store.Hit) !void {
    if (hits.len == 0) try w.writeAll("No results.\n");
    for (hits, 1..) |hit, n| {
        try w.print("{d}. ", .{n});
        try mcp.writeCitationLines(w, hit.citation, .{ .indent = "   ", .anchor_in_url = true });
        try w.writeAll("\n   ");
        // One line per result: the excerpt's own line breaks become spaces.
        for (hit.snippet) |ch| try w.writeByte(if (ch == '\n' or ch == '\r') ' ' else ch);
        try w.writeAll("\n\n");
    }
    try w.flush();
}

fn setGrant(init: std.process.Init, path: [:0]const u8, args: Args, granted: bool) u8 {
    if (args.positional.items.len != 1 or args.collections.items.len != 0)
        return bad("{s} takes one collection", .{if (granted) "grant" else "revoke"});
    const name = args.positional.items[0];
    const db = openWriter(init.io, path) orelse return 1;
    defer db.close();
    const found = db.setGrant(name, granted) catch |err|
        return failed("cannot change the grant: {s} ({s})", .{ @errorName(err), db.errmsg() });
    if (!found) {
        std.debug.print("error: no collection named \"{s}\". Collections:", .{name});
        const all = db.collections(init.arena.allocator()) catch &.{};
        for (all) |c| std.debug.print(" {s}", .{c.name});
        std.debug.print("\n", .{});
        return 1;
    }
    std.debug.print("{s} \"{s}\": MCP clients {s} read it.\n", .{
        if (granted) "Granted" else "Revoked", name, if (granted) "can now" else "can no longer",
    });
    return 0;
}

fn serve(init: std.process.Init, gpa: std.mem.Allocator, path: [:0]const u8, version: []const u8, args: Args) u8 {
    if (args.positional.items.len != 0) return bad("mcp takes only --collection options", .{});
    var service: embed.ServiceEmbedder = .{ .io = init.io, .gpa = gpa, .env = init.environ_map, .timeout_ms = embed.ServiceEmbedder.query_timeout_ms };
    const server: mcp.Server = .{
        .db_path = path,
        .collections = args.collections.items,
        .version = version,
        .embed_query = embedQuery,
        .embed_query_ctx = &service,
    };
    const in_buf = gpa.alloc(u8, mcp.max_line_bytes) catch return oom();
    defer gpa.free(in_buf);
    var out_buf: [16 * 1024]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, in_buf);
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    server.serve(gpa, &in.interface, &out.interface) catch |err|
        return failed("research mcp stopped: {s}", .{@errorName(err)});
    return 0;
}

/// `ghostpen research bench`: how long the exact scan takes. A scratch
/// database beside the real one gets `--chunks` random unit vectors, half
/// in each of two collections, and is deleted afterwards.
fn bench(init: std.process.Init, path: [:0]const u8, args: Args) u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    if (args.positional.items.len != 0 or args.collections.items.len != 0) return bad("bench takes only --chunks", .{});
    if (args.chunks < 2 or args.chunks > 1_000_000) return bad("--chunks takes 2 to 1000000", .{});
    const scratch = std.fmt.allocPrintSentinel(arena, "{s}.bench", .{path}, 0) catch return oom();
    const cwd = std.Io.Dir.cwd();
    const sidecars = [_][]const u8{ "", "-wal", "-shm" };
    for (sidecars) |suffix| cwd.deleteFile(io, std.mem.concat(arena, u8, &.{ scratch, suffix }) catch return oom()) catch {};
    defer for (sidecars) |suffix| cwd.deleteFile(io, std.mem.concat(arena, u8, &.{ scratch, suffix }) catch "") catch {};

    const db = openWriter(io, scratch) orelse return 1;
    defer db.close();
    const result = benchRun(io, arena, db, args.chunks) catch |err|
        return failed("bench failed: {s} ({s})", .{ @errorName(err), db.errmsg() });
    std.debug.print(
        \\Exact scan, {d} chunks of {d} dimensions (SQLite {s}, {s} build):
        \\  every collection ({d} eligible): {d:.2} ms a query
        \\  one collection   ({d} eligible): {d:.2} ms a query
        \\  hybrid search, one collection (keyword + scan + fusion + 10 results): {d:.2} ms
        \\
    , .{
        args.chunks,      store.vector_dims, sqlite.version(), @tagName(builtin.mode),
        args.chunks,      result.all_ms,     args.chunks / 2,  result.one_ms,
        result.hybrid_ms,
    });
    return 0;
}

const BenchResult = struct { all_ms: f64, one_ms: f64, hybrid_ms: f64 };

fn benchRun(io: std.Io, arena: std.mem.Allocator, db: store.Store, chunks: usize) !BenchResult {
    const blocks_per_source = 50;
    const runs = 20;
    var prng: std.Random.DefaultPrng = .init(0x6768_6f73_7470_656e);
    const random = prng.random();
    const gen = try db.ensureGeneration(arena, .{ .model = "bench", .model_digest = "sha256:bench", .prefix_version = 1, .chunker_version = 1 });

    var made: usize = 0;
    var source: usize = 0;
    var scratch_state: std.heap.ArenaAllocator = .init(arena);
    defer scratch_state.deinit();
    while (made < chunks) : (source += 1) {
        _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();
        const n = @min(blocks_per_source, chunks - made);
        const blocks = try scratch.alloc(store.Block, n);
        for (blocks, 0..) |*b, i| b.* = .{
            .kind = .paragraph,
            .text = try std.fmt.allocPrint(scratch, "Passage {d} of source {d} about orchids, moths and the weather.", .{ i, source }),
            .start = i * 80,
            .end = i * 80 + 70,
        };
        const url = try std.fmt.allocPrint(scratch, "https://bench.invalid/{d}", .{source});
        // Sources alternate between the collections: each holds half.
        const published = try db.publish(if (made % (2 * blocks_per_source) == 0) "even" else "odd", .{
            .submitted_url = url,
            .canonical_url = url,
            .final_url = url,
            .title = "Bench",
            .blocks = blocks,
        });
        const pending = try db.pendingEvidence(scratch, try db.everything(scratch), gen.id, 0, n);
        const rows = try scratch.alloc(store.VectorRow, pending.len);
        for (rows, pending) |*row, block| row.* = .{
            .evidence_id = block.evidence_id,
            .revision_id = published.revision_id,
            .char_start = 0,
            .char_end = block.text.len,
            .tokens = 20,
            .vector = try randomUnit(scratch, random),
        };
        _ = try db.attachVectors(gen.id, rows);
        made += n;
    }

    const all = try db.everything(arena);
    const one = all.only((try db.collectionId("even")) orelse return error.Sqlite);
    const query = try randomUnit(arena, random);
    var result: BenchResult = .{ .all_ms = 0, .one_ms = 0, .hybrid_ms = 0 };
    inline for (.{ "all_ms", "one_ms", "hybrid_ms" }, .{ all, one, one }, .{ false, false, true }) |field, scope, hybrid| {
        // Once unmeasured: the pages are in the cache after it, as they are
        // for any search but the first.
        _ = try db.vectorCandidates(arena, scope, gen.id, query, store.hybrid_candidates);
        const start = std.Io.Clock.awake.now(io);
        for (0..runs) |_| {
            _ = scratch_state.reset(.retain_capacity);
            const scratch = scratch_state.allocator();
            if (hybrid) {
                _ = try db.searchHybrid(scratch, scope, "orchids weather", .{ .vector = query, .model_digest = "sha256:bench" }, 10);
            } else {
                _ = try db.vectorCandidates(scratch, scope, gen.id, query, store.hybrid_candidates);
            }
        }
        const ns = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        @field(result, field) = @as(f64, @floatFromInt(ns)) / 1e6 / runs;
    }
    return result;
}

fn randomUnit(arena: std.mem.Allocator, random: std.Random) ![]f32 {
    const v = try arena.alloc(f32, store.vector_dims);
    var sum: f64 = 0;
    for (v) |*x| {
        x.* = random.floatNorm(f32);
        sum += @as(f64, x.*) * @as(f64, x.*);
    }
    const scale: f32 = @floatCast(1.0 / @sqrt(sum));
    for (v) |*x| x.* *= scale;
    return v;
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

fn parseWords(arena: std.mem.Allocator, words: []const []const u8) !Parsed {
    return parse(arena, words);
}

test "the command line: commands, options with their values, and what is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const add_args = (try parseWords(arena, &.{ "add", "https://example.org/a", "--collection", "plants" })).run;
    try testing.expectEqual(Command.add, add_args.command);
    try testing.expectEqualStrings("https://example.org/a", add_args.positional.items[0]);
    try testing.expectEqualStrings("plants", add_args.collections.items[0]);

    const describe_args = (try parseWords(arena, &.{ "describe", "--collection", "plants" })).run;
    try testing.expectEqual(Command.describe, describe_args.command);
    try testing.expectEqualStrings("plants", describe_args.collections.items[0]);
    // `--` ends the options: a file named like one is still a file.
    const dashed = (try parseWords(arena, &.{ "add-video", "--collection", "talks", "--", "--limit", "-h" })).run;
    try testing.expectEqual(Command.@"add-video", dashed.command);
    try testing.expectEqualStrings("talks", dashed.collections.items[0]);
    try testing.expectEqual(@as(usize, 2), dashed.positional.items.len);
    try testing.expectEqualStrings("--limit", dashed.positional.items[0]);
    try testing.expectEqualStrings("-h", dashed.positional.items[1]);
    try testing.expectEqualStrings("--mode.mp4", (try parseWords(arena, &.{ "add-video", "--", "--mode.mp4" })).run.positional.items[0]);
    try testing.expect((try parseWords(arena, &.{ "add-video", "--mode.mp4" })) == .bad);

    // A query is every word that isn't an option, wherever the options are.
    const search_args = (try parseWords(arena, &.{ "search", "sphinx", "--limit", "3", "moth", "--mode", "keyword" })).run;
    try testing.expectEqual(Command.search, search_args.command);
    try testing.expectEqual(@as(usize, 2), search_args.positional.items.len);
    try testing.expectEqual(@as(usize, 3), search_args.limit);
    try testing.expectEqual(Mode.keyword, search_args.mode);
    const defaults = (try parseWords(arena, &.{ "search", "moth" })).run;
    try testing.expectEqual(@as(usize, 10), defaults.limit);
    try testing.expectEqual(Mode.auto, defaults.mode);

    const mcp_args = (try parseWords(arena, &.{ "mcp", "--collection", "3", "--collection", "plants" })).run;
    try testing.expectEqual(@as(usize, 2), mcp_args.collections.items.len);
    try testing.expectEqual(Command.embed, (try parseWords(arena, &.{"embed"})).run.command);
    try testing.expectEqual(@as(usize, 500), (try parseWords(arena, &.{ "bench", "--chunks", "500" })).run.chunks);

    try testing.expectEqual(@as(u8, 2), (try parseWords(arena, &.{})).help);
    try testing.expectEqual(@as(u8, 0), (try parseWords(arena, &.{"--help"})).help);
    try testing.expectEqual(@as(u8, 0), (try parseWords(arena, &.{ "search", "moth", "-h" })).help);

    const refused = [_]struct { []const []const u8, []const u8 }{
        .{ &.{"delete"}, "unknown research command: delete" },
        .{ &.{ "search", "moth", "--fuzzy" }, "unknown option: --fuzzy" },
        .{ &.{ "search", "moth", "--limit" }, "--limit needs a value" },
        .{ &.{ "add", "a.html", "--collection" }, "--collection needs a value" },
        .{ &.{ "search", "moth", "--limit", "many" }, "--limit takes a number" },
        .{ &.{ "search", "moth", "--limit", "-1" }, "--limit takes a number" },
        .{ &.{ "search", "moth", "--mode", "vector" }, "--mode takes auto, keyword or hybrid" },
    };
    for (refused) |case| try testing.expectEqualStrings(case[1], (try parseWords(arena, case[0])).bad);
}

test "a named collection: one, of a sane length, never a number; the database path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var why: []const u8 = "";

    try testing.expectEqualStrings(store.default_collection, collectionName((try parseWords(arena, &.{ "add", "a.html" })).run, &why).?);
    try testing.expectEqualStrings("plants", collectionName((try parseWords(arena, &.{ "add", "a.html", "--collection", "plants" })).run, &why).?);
    // "3" would be read back as collection number 3.
    try testing.expectEqual(@as(?[]const u8, null), collectionName((try parseWords(arena, &.{ "add", "a.html", "--collection", "3" })).run, &why));
    try testing.expectEqualStrings("a collection name can't be a number", why);
    try testing.expectEqual(@as(?[]const u8, null), collectionName((try parseWords(arena, &.{ "add", "a.html", "--collection", "" })).run, &why));
    try testing.expectEqual(@as(?[]const u8, null), collectionName((try parseWords(arena, &.{ "add", "a.html", "--collection", "a", "--collection", "b" })).run, &why));
    try testing.expectEqualStrings("takes one --collection", why);

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("GHOSTPEN_RESEARCH_DB", "/tmp/x/research.db");
    try testing.expectEqualStrings("/tmp/x/research.db", try databasePath(testing.allocator, arena, &env));
}
