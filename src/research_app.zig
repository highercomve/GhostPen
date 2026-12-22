//! What every desktop Research command shares: the process state it reads
//! (through src/app_services.zig, never the app entry point), the library
//! it opens and the progress events it sends.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const images = @import("research_images.zig");
const cli = @import("research_cli.zig");
const services = @import("app_services.zig");
const llm_models = @import("llm_models.zig");

pub const Settings = services.Settings;

/// Tests stand in for the app's environment and settings with these.
pub var test_env: ?*const std.process.Environ.Map = null;
pub var test_settings: ?Settings = null;

pub fn io() std.Io {
    return services.io();
}

pub fn env() *const std.process.Environ.Map {
    if (builtin.is_test) return test_env.?;
    return services.context.?.environ_map.*;
}

/// The app's settings as they are now.
pub fn settings(arena: std.mem.Allocator) !Settings {
    if (builtin.is_test) return test_settings orelse .{};
    return services.context.?.shared.get(io(), arena);
}

/// GhostPen's model folders: its own and the ones it searches.
pub fn llmDirs(arena: std.mem.Allocator) !llm_models.Dirs {
    // Tests have no model folder of their own.
    if (builtin.is_test) return llm_models.dirs(arena, "", env());
    return services.context.?.llmDirs(arena);
}

/// Where the research library is (src/research_cli.zig `databasePath`).
pub fn databasePath(arena: std.mem.Allocator) ![:0]const u8 {
    return cli.databasePath(arena, arena, env());
}

/// The typed emitter for capture and indexing progress (any thread).
pub const events = oriel.App.events(struct { @"ghostpen://research-progress": Progress });

pub const Progress = struct {
    job_id: []const u8,
    stage: enum { reading, describing_images, saving, embedding, ready, keyword_only },
    reason: ?[]const u8 = null,
    published: ?Published = null,
    image_index: ?usize = null,
    image_total: ?usize = null,
};

pub const Published = struct {
    source_id: i64,
    revision_id: i64,
    collection_id: i64,
    new_revision: bool,
    evidence_count: usize,
    title: []const u8,
    first_evidence_id: i64,
    skipped_images: []const images.Skip = &.{},
};

var open_mutex: std.Io.Mutex = .init;

pub fn imageCacheDir(arena: std.mem.Allocator) ![]const u8 {
    return images.cacheDir(arena, try databasePath(arena));
}

pub fn openAt(lib_io: std.Io, path: [:0]const u8) !store.Store {
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(lib_io, dir);
    return store.Store.open(path, null);
}

pub fn openLibrary(arena: std.mem.Allocator) !store.Store {
    const path = try databasePath(arena);
    // Concurrent IPC calls can be the first to open a new library. Let one
    // initialize WAL and migrate the schema before the others open it.
    open_mutex.lockUncancelable(io());
    defer open_mutex.unlock(io());
    return openAt(io(), path) catch |err|
        oriel.ipc.fail("Could not open the research library ({s}).", .{@errorName(err)});
}

pub fn libraryScope(db: store.Store, arena: std.mem.Allocator, collection: ?i64) !store.Scope {
    const all = try db.everything(arena);
    return if (collection) |id| all.only(id) else all;
}

pub fn progress(job_id: []const u8, stage: @FieldType(Progress, "stage")) void {
    if (job_id.len > 0) events.emit(.@"ghostpen://research-progress", .{ .job_id = job_id, .stage = stage });
}

pub fn checkCollection(name: []const u8) ![]const u8 {
    const collection = std.mem.trim(u8, name, " \t\r\n");
    if (store.nameProblem(collection)) |problem| return switch (problem) {
        .length => oriel.ipc.fail("Enter a collection name of 1 to 100 bytes.", .{}),
        .number => oriel.ipc.fail("A collection name must include more than a number.", .{}),
    };
    return collection;
}
